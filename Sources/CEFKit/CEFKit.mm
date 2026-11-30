// The Objective-C++ side of CEFKit: CEF's C++ client interfaces, turned into SATBrowserView and its delegate.
// See include/CEFKit.h. Everything here runs on CEF's UI thread (the main thread) unless a comment says otherwise.

#import "CEFKit.h"

#include <atomic>
#include <map>
#include <mutex>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_version.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_cookie.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"
#include "include/cef_request_context.h"
#include "include/cef_resource_handler.h"
#include "include/cef_scheme.h"
#include "include/wrapper/cef_closure_task.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"
#include "include/base/cef_callback.h"

NSString *const SATWebRootScheme = @"satellite-ext";

static NSString *NS(const CefString &s) { return [NSString stringWithUTF8String:s.ToString().c_str()] ?: @""; }
static CefString CS(NSString *s) { return CefString(s ? s.UTF8String : ""); }

// MARK: - Bookkeeping

/// Live browsers, so quitting can close them all first.
static int gBrowserCount = 0;
static NSMutableArray<void (^)(void)> *gAllClosed;
static NSHashTable<SATBrowserView *> *gViews;
static id<SATSchemeHandler> gSchemeHandler;
static std::mutex gSchemeMutex;
/// satellite-ext:// requests' initiating origin, by request id, from the request handler to the scheme factory.
/// Both run on the IO thread; the lock is for safety.
static std::mutex gInitiatorMutex;
static std::map<uint64_t, std::string> gInitiators;
static CefRefPtr<CefRequestContext> gEphemeralContext;

static void BrowserClosed() {
    if (--gBrowserCount == 0 && gAllClosed.count) {
        NSArray *blocks = [gAllClosed copy];
        [gAllClosed removeAllObjects];
        for (void (^block)(void) in blocks) block();
    }
}

// MARK: - Objective-C value classes

@interface SATPopupRequest ()
@property (nonatomic, readwrite, copy) NSString *url, *frameName;
@property (nonatomic, readwrite) BOOL userGesture, isPopup, inBackground, hasX, hasY, hasWidth, hasHeight;
@property (nonatomic, readwrite) double x, y, width, height;
@end
@implementation SATPopupRequest
@end

@interface SATMenuEntry ()
@property (nonatomic, readwrite, copy) NSString *title;
@property (nonatomic, readwrite) NSInteger commandID;
@property (nonatomic, readwrite) BOOL isSeparator, isEnabled, isChecked;
@property (nonatomic, readwrite, copy, nullable) NSArray<SATMenuEntry *> *submenu;
@end
@implementation SATMenuEntry
@end

@interface SATContextMenuRequest ()
@property (nonatomic, readwrite, copy) NSArray<SATMenuEntry *> *entries;
@property (nonatomic, readwrite, copy) NSString *selectionText, *linkURL, *frameURL;
@property (nonatomic, readwrite) BOOL isEditable;
@property (nonatomic, readwrite) NSPoint location;
@end
@implementation SATContextMenuRequest
@end

static NSArray<SATMenuEntry *> *Entries(CefRefPtr<CefMenuModel> model) {
    NSMutableArray *list = [NSMutableArray array];
    for (size_t i = 0; i < model->GetCount(); i++) {
        SATMenuEntry *entry = [SATMenuEntry new];
        cef_menu_item_type_t type = model->GetTypeAt(i);
        entry.isSeparator = type == MENUITEMTYPE_SEPARATOR;
        entry.title = [NS(model->GetLabelAt(i)) stringByReplacingOccurrencesOfString:@"&" withString:@""];
        entry.commandID = model->GetCommandIdAt(i);
        entry.isEnabled = model->IsEnabledAt(i);
        entry.isChecked = model->IsCheckedAt(i);
        if (type == MENUITEMTYPE_SUBMENU && model->GetSubMenuAt(i)) entry.submenu = Entries(model->GetSubMenuAt(i));
        [list addObject:entry];
    }
    return list;
}

// MARK: - Scheme handler (satellite-ext://)

/// The state one request shares between CEF's IO thread and the thread the Swift handler answers on.
struct SchemeState {
    std::mutex lock;
    bool responded = false, finished = false, failed = false, cancelled = false;
    int status = 200;
    std::string statusText, mimeType;
    std::map<std::string, std::string> headers;
    int64_t length = -1;
    std::vector<uint8_t> buffer;
    size_t offset = 0;
    CefRefPtr<CefCallback> openCallback;
    // A read waiting for data.
    void *pendingOut = nullptr;
    int pendingSize = 0;
    CefRefPtr<CefResourceReadCallback> pendingRead;
    // A skip waiting for data (CEF serves Range requests by skipping to the range's start).
    int64_t pendingSkip = 0;
    CefRefPtr<CefResourceSkipCallback> pendingSkipCallback;

    /// Skips up to `count` bytes. Sets `skipped` to what was skipped now: > 0 done; 0 waiting (`callback` is
    /// kept and run later by `serveSkipLocked`); < 0 failed. Call with `lock` held.
    CefRefPtr<CefResourceSkipCallback> skipLocked(int64_t count, CefRefPtr<CefResourceSkipCallback> callback, int64_t &skipped) {
        size_t available = buffer.size() - offset;
        if (available > 0) {
            size_t n = std::min(available, (size_t)count);
            offset += n;
            skipped = (int64_t)n;
        } else if (failed || finished || cancelled) {
            skipped = -2;
        } else {
            skipped = 0;
            pendingSkip = count;
            pendingSkipCallback = callback;
        }
        return nullptr;
    }

    /// Finishes a waiting skip if there is something for it. Call with `lock` held; run the returned callback
    /// with `result` outside the lock.
    CefRefPtr<CefResourceSkipCallback> serveSkipLocked(int64_t &result) {
        if (!pendingSkipCallback) return nullptr;
        size_t available = buffer.size() - offset;
        if (available == 0 && !finished && !failed) return nullptr;
        if (available == 0) result = -2;
        else {
            size_t n = std::min(available, (size_t)pendingSkip);
            offset += n;
            result = (int64_t)n;
        }
        CefRefPtr<CefResourceSkipCallback> callback = pendingSkipCallback;
        pendingSkipCallback = nullptr;
        pendingSkip = 0;
        return callback;
    }

    /// Fills a waiting read if there is something for it. Call with `lock` held; returns the callback to run
    /// (outside the lock) and the value to give it.
    CefRefPtr<CefResourceReadCallback> serveLocked(int &result) {
        if (!pendingRead) return nullptr;
        size_t available = buffer.size() - offset;
        if (available == 0 && !finished && !failed) return nullptr;
        if (failed) result = -2;
        else if (available == 0) result = 0;   // done
        else {
            size_t n = std::min(available, (size_t)pendingSize);
            memcpy(pendingOut, buffer.data() + offset, n);
            offset += n;
            result = (int)n;
            if (offset > (1 << 20) && offset == buffer.size()) { buffer.clear(); offset = 0; }
        }
        CefRefPtr<CefResourceReadCallback> callback = pendingRead;
        pendingRead = nullptr;
        pendingOut = nullptr;
        return callback;
    }
};

@interface SATSchemeTask () {
@public
    std::shared_ptr<SchemeState> _state;
}
@property (nonatomic, readwrite, copy) NSString *url, *method, *mainDocumentURL;
@property (nonatomic, readwrite, copy) NSDictionary<NSString *, NSString *> *headers;
@end

@implementation SATSchemeTask
- (BOOL)isCancelled {
    std::lock_guard<std::mutex> guard(_state->lock);
    return _state->cancelled;
}
- (void)respondWithStatus:(NSInteger)status statusText:(NSString *)statusText mimeType:(NSString *)mimeType
                  headers:(NSDictionary<NSString *, NSString *> *)headers length:(int64_t)length {
    CefRefPtr<CefCallback> open;
    {
        std::lock_guard<std::mutex> guard(_state->lock);
        if (_state->responded) return;
        _state->responded = true;
        _state->status = (int)status;
        _state->statusText = statusText.UTF8String ?: "";
        _state->mimeType = mimeType.UTF8String ?: "";
        _state->length = length;
        for (NSString *key in headers) _state->headers[key.UTF8String] = headers[key].UTF8String ?: "";
        open = _state->openCallback;
        _state->openCallback = nullptr;
    }
    if (open) open->Continue();
}
- (void)appendData:(NSData *)data {
    int result = 0;
    int64_t skipped = 0;
    CefRefPtr<CefResourceReadCallback> callback;
    CefRefPtr<CefResourceSkipCallback> skip;
    {
        std::lock_guard<std::mutex> guard(_state->lock);
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        _state->buffer.insert(_state->buffer.end(), bytes, bytes + data.length);
        skip = _state->serveSkipLocked(skipped);
        callback = _state->serveLocked(result);
    }
    if (skip) skip->Continue(skipped);
    if (callback) callback->Continue(result);
}
- (void)finish {
    int result = 0;
    int64_t skipped = 0;
    CefRefPtr<CefResourceReadCallback> callback;
    CefRefPtr<CefResourceSkipCallback> skip;
    {
        std::lock_guard<std::mutex> guard(_state->lock);
        _state->finished = true;
        skip = _state->serveSkipLocked(skipped);
        callback = _state->serveLocked(result);
    }
    if (skip) skip->Continue(skipped);
    if (callback) callback->Continue(result);
}
@end

class SchemeResourceHandler : public CefResourceHandler {
 public:
    SchemeResourceHandler(SATSchemeTask *task) : task_(task), state_(task->_state) {}

    bool Open(CefRefPtr<CefRequest> request, bool &handle_request, CefRefPtr<CefCallback> callback) override {
        handle_request = false;
        {
            std::lock_guard<std::mutex> guard(state_->lock);
            state_->openCallback = callback;
        }
        id<SATSchemeHandler> handler;
        {
            std::lock_guard<std::mutex> guard(gSchemeMutex);
            handler = gSchemeHandler;
        }
        SATSchemeTask *task = task_;
        if (!handler) {
            [task respondWithStatus:404 statusText:@"Not Found" mimeType:@"text/plain" headers:@{} length:0];
            [task finish];
            return true;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [handler startTask:task]; });
        return true;
    }

    void GetResponseHeaders(CefRefPtr<CefResponse> response, int64_t &response_length, CefString &redirectUrl) override {
        std::lock_guard<std::mutex> guard(state_->lock);
        response->SetStatus(state_->status);
        response->SetStatusText(state_->statusText);
        response->SetMimeType(state_->mimeType);
        CefResponse::HeaderMap map;
        for (auto &pair : state_->headers) map.insert(std::make_pair(CefString(pair.first), CefString(pair.second)));
        response->SetHeaderMap(map);
        response_length = state_->length;
    }

    /// A Range request: CEF asks to skip to the start of the range. When the app answered with just that range
    /// (206), its body already starts there, so the skip is reported done without consuming anything. Otherwise
    /// (the app sent the whole resource) the bytes are skipped, waiting for them if they haven't arrived yet.
    bool Skip(int64_t bytes_to_skip, int64_t &bytes_skipped, CefRefPtr<CefResourceSkipCallback> callback) override {
        std::lock_guard<std::mutex> guard(state_->lock);
        if (state_->status == 206) {
            bytes_skipped = bytes_to_skip;
            return true;
        }
        int64_t skipped = 0;
        state_->skipLocked(bytes_to_skip, callback, skipped);
        bytes_skipped = skipped;
        return skipped >= 0;
    }

    bool Read(void *data_out, int bytes_to_read, int &bytes_read, CefRefPtr<CefResourceReadCallback> callback) override {
        std::lock_guard<std::mutex> guard(state_->lock);
        size_t available = state_->buffer.size() - state_->offset;
        if (available > 0) {
            size_t n = std::min(available, (size_t)bytes_to_read);
            memcpy(data_out, state_->buffer.data() + state_->offset, n);
            state_->offset += n;
            bytes_read = (int)n;
            return true;
        }
        if (state_->failed) { bytes_read = -2; return false; }
        if (state_->finished) { bytes_read = 0; return false; }
        state_->pendingOut = data_out;
        state_->pendingSize = bytes_to_read;
        state_->pendingRead = callback;
        bytes_read = 0;
        return true;
    }

    void Cancel() override {
        std::lock_guard<std::mutex> guard(state_->lock);
        state_->cancelled = true;
        state_->pendingRead = nullptr;
        state_->openCallback = nullptr;
    }

 private:
    SATSchemeTask *task_;
    std::shared_ptr<SchemeState> state_;
    IMPLEMENT_REFCOUNTING(SchemeResourceHandler);
};

class SchemeFactory : public CefSchemeHandlerFactory {
 public:
    // IO thread.
    CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                                         const CefString &scheme_name, CefRefPtr<CefRequest> request) override {
        SATSchemeTask *task = [SATSchemeTask new];
        task->_state = std::make_shared<SchemeState>();
        task.url = NS(request->GetURL());
        task.method = NS(request->GetMethod());
        CefRequest::HeaderMap map;
        request->GetHeaderMap(map);
        NSMutableDictionary *headers = [NSMutableDictionary dictionary];
        for (auto &pair : map) headers[NS(pair.first)] = NS(pair.second);
        task.headers = headers;
        // The page a request belongs to: the request itself for a document, else the origin that made it, as the
        // browser recorded it (see SATClient::GetResourceRequestHandler), else the frame's address.
        auto type = request->GetResourceType();
        if (type == RT_MAIN_FRAME || type == RT_SUB_FRAME) {
            task.mainDocumentURL = task.url;
        } else {
            std::string initiator;
            {
                std::lock_guard<std::mutex> guard(gInitiatorMutex);
                auto found = gInitiators.find(request->GetIdentifier());
                if (found != gInitiators.end()) { initiator = found->second; gInitiators.erase(found); }
            }
            // An origin ("satellite-ext://pages-test"); "null" for opaque ones, which match nothing.
            if (!initiator.empty() && initiator != "null") task.mainDocumentURL = [NSString stringWithFormat:@"%s/", initiator.c_str()];
            else task.mainDocumentURL = frame ? NS(frame->GetURL()) : @"";
        }
        return new SchemeResourceHandler(task);
    }
    IMPLEMENT_REFCOUNTING(SchemeFactory);
};

// MARK: - Local documents (loadHTML:baseURL:)

/// Answers one request with a fixed HTML document.
class StringResourceHandler : public CefResourceHandler {
 public:
    explicit StringResourceHandler(std::string body) : body_(std::move(body)) {}
    bool Open(CefRefPtr<CefRequest> request, bool &handle_request, CefRefPtr<CefCallback> callback) override {
        handle_request = true;
        return true;
    }
    void GetResponseHeaders(CefRefPtr<CefResponse> response, int64_t &response_length, CefString &redirectUrl) override {
        response->SetStatus(200);
        response->SetStatusText("OK");
        response->SetMimeType("text/html");
        response->SetCharset("utf-8");
        response_length = (int64_t)body_.size();
    }
    bool Read(void *data_out, int bytes_to_read, int &bytes_read, CefRefPtr<CefResourceReadCallback> callback) override {
        size_t n = std::min(body_.size() - offset_, (size_t)bytes_to_read);
        if (n == 0) { bytes_read = 0; return false; }
        memcpy(data_out, body_.data() + offset_, n);
        offset_ += n;
        bytes_read = (int)n;
        return true;
    }
    void Cancel() override {}
 private:
    std::string body_;
    size_t offset_ = 0;
    IMPLEMENT_REFCOUNTING(StringResourceHandler);
};

/// Documents waiting to be shown, by browser and address. Touched from the UI and IO threads.
static std::mutex gLocalMutex;
static std::map<std::pair<int, std::string>, std::string> gLocalDocuments;

class LocalDocumentRequestHandler : public CefResourceRequestHandler {
 public:
    explicit LocalDocumentRequestHandler(std::string body) : body_(std::move(body)) {}
    CefRefPtr<CefResourceHandler> GetResourceHandler(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                                                     CefRefPtr<CefRequest> request) override {
        return new StringResourceHandler(body_);
    }
 private:
    std::string body_;
    IMPLEMENT_REFCOUNTING(LocalDocumentRequestHandler);
};

// MARK: - Client

class SATClient;

@interface SATBrowserView ()
- (CefRefPtr<SATClient>)cef_client;
- (void)cef_afterCreated:(CefRefPtr<CefBrowser>)browser;
- (void)cef_beforeClose;
- (void)cef_devTools:(const void *)message size:(size_t)size;
- (void)cef_devToolsAttached:(BOOL)attached;
- (void)cef_stateChanged;
@property (nonatomic, readwrite, copy, nullable) NSString *url;
@property (nonatomic, readwrite, copy, nullable) NSString *title;
@property (nonatomic, readwrite) BOOL isLoading, canGoBack, canGoForward;
@end

class SATClient;

class DevToolsObserver : public CefDevToolsMessageObserver {
 public:
    explicit DevToolsObserver(SATBrowserView *view) : view_(view) {}
    bool OnDevToolsMessage(CefRefPtr<CefBrowser> browser, const void *message, size_t message_size) override {
        [view_ cef_devTools:message size:message_size];
        return true;
    }
    void OnDevToolsAgentAttached(CefRefPtr<CefBrowser> browser) override { [view_ cef_devToolsAttached:YES]; }
    void OnDevToolsAgentDetached(CefRefPtr<CefBrowser> browser) override { [view_ cef_devToolsAttached:NO]; }
 private:
    __weak SATBrowserView *view_;
    IMPLEMENT_REFCOUNTING(DevToolsObserver);
};

class SATClient : public CefClient,
                  public CefLifeSpanHandler,
                  public CefDisplayHandler,
                  public CefLoadHandler,
                  public CefRequestHandler,
                  public CefJSDialogHandler,
                  public CefDialogHandler,
                  public CefPermissionHandler,
                  public CefDownloadHandler,
                  public CefContextMenuHandler {
 public:
    explicit SATClient(SATBrowserView *view) : view_(view) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
    CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }
    CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
    CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }

    id<SATBrowserDelegate> delegate() { return view_.delegate; }

    // Life span

    bool OnBeforePopup(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int popup_id,
                       const CefString &target_url, const CefString &target_frame_name,
                       WindowOpenDisposition target_disposition, bool user_gesture,
                       const CefPopupFeatures &features, CefWindowInfo &windowInfo, CefRefPtr<CefClient> &client,
                       CefBrowserSettings &settings, CefRefPtr<CefDictionaryValue> &extra_info,
                       bool *no_javascript_access) override {
        SATBrowserView *view = view_;
        id<SATBrowserDelegate> d = view.delegate;
        if (!view || !d) return true;
        SATPopupRequest *request = [SATPopupRequest new];
        request.url = NS(target_url);
        request.frameName = NS(target_frame_name);
        request.userGesture = user_gesture;
        request.isPopup = target_disposition == CEF_WOD_NEW_POPUP || target_disposition == CEF_WOD_NEW_WINDOW;
        request.inBackground = target_disposition == CEF_WOD_NEW_BACKGROUND_TAB;
        request.hasX = features.xSet; request.x = features.x;
        request.hasY = features.ySet; request.y = features.y;
        request.hasWidth = features.widthSet; request.width = features.width;
        request.hasHeight = features.heightSet; request.height = features.height;
        // window.open and target=_blank: the new page keeps its opener, so CEF fills a view the app provides.
        SATBrowserView *popup = [d browserView:view createPopup:request];
        if (!popup) return true;
        windowInfo.SetAsChild((__bridge void *)popup, CefRect(0, 0, (int)NSWidth(popup.bounds), (int)NSHeight(popup.bounds)));
        windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
        client = [popup cef_client];
        return false;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        gBrowserCount++;
        [view_ cef_afterCreated:browser];
    }

    /// Returning false would have CEF send a close to the browser's top-level window, which in Satellite is a
    /// window full of other pages that stays open (the main window only hides). So the close is finished here
    /// instead: the browser's own view leaves the hierarchy, which destroys it, and OnBeforeClose follows.
    bool DoClose(CefRefPtr<CefBrowser> browser) override {
        NSView *child = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
        [child removeFromSuperview];
        return true;
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        {
            std::lock_guard<std::mutex> guard(gLocalMutex);
            int id = browser->GetIdentifier();
            for (auto it = gLocalDocuments.begin(); it != gLocalDocuments.end();) {
                it = it->first.first == id ? gLocalDocuments.erase(it) : std::next(it);
            }
        }
        [view_ cef_beforeClose];
        BrowserClosed();
    }

    // Display

    void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString &url) override {
        if (!frame->IsMain()) return;
        view_.url = NS(url);
        [view_ cef_stateChanged];
    }

    void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) override {
        view_.title = NS(title);
        [view_ cef_stateChanged];
    }

    // Load

    void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool isLoading, bool canGoBack, bool canGoForward) override {
        view_.isLoading = isLoading;
        view_.canGoBack = canGoBack;
        view_.canGoForward = canGoForward;
        [view_ cef_stateChanged];
    }

    void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType transition_type) override {
        if (frame->IsMain()) [delegate() browserViewDidCommitMainFrame:view_];
    }

    void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) override {
        if (frame->IsMain()) [delegate() browserViewDidFinishMainFrame:view_ status:httpStatusCode];
    }

    void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, ErrorCode errorCode,
                     const CefString &errorText, const CefString &failedUrl) override {
        [delegate() browserView:view_ didFailLoadWithCode:errorCode text:NS(errorText) url:NS(failedUrl) mainFrame:frame->IsMain()];
    }

    // Requests

    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request,
                        bool user_gesture, bool is_redirect) override {
        id<SATBrowserDelegate> d = delegate();
        if (!d) return false;
        return ![d browserView:view_ shouldNavigateTo:NS(request->GetURL()) mainFrame:frame->IsMain()
                   userGesture:user_gesture redirect:is_redirect];
    }

    bool OnOpenURLFromTab(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString &target_url,
                          WindowOpenDisposition target_disposition, bool user_gesture) override {
        if (target_disposition != CEF_WOD_NEW_BACKGROUND_TAB && target_disposition != CEF_WOD_NEW_FOREGROUND_TAB) return false;
        SATPopupRequest *request = [SATPopupRequest new];
        request.url = NS(target_url);
        request.frameName = @"";
        request.userGesture = user_gesture;
        request.inBackground = target_disposition == CEF_WOD_NEW_BACKGROUND_TAB;
        return [delegate() browserView:view_ openInNewTab:request];
    }

    // IO thread.
    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
        CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request, bool is_navigation,
        bool is_download, const CefString &request_initiator, bool &disable_default_handling) override {
        // satellite-ext:// subresources: the scheme handler needs to know which page asked. The initiator is the
        // origin the browser itself recorded for the request (pages can't set it); the frame's own address can
        // still read about:blank while its document commits, which would refuse a page's first requests.
        std::string url = request->GetURL().ToString();
        if (!is_navigation && url.rfind(std::string(SATWebRootScheme.UTF8String) + "://", 0) == 0 && !request_initiator.empty()) {
            std::lock_guard<std::mutex> guard(gInitiatorMutex);
            gInitiators[request->GetIdentifier()] = request_initiator.ToString();
        }
        if (!is_navigation || !browser) return nullptr;
        std::lock_guard<std::mutex> guard(gLocalMutex);
        auto key = std::make_pair(browser->GetIdentifier(), request->GetURL().ToString());
        auto found = gLocalDocuments.find(key);
        if (found == gLocalDocuments.end()) return nullptr;
        // Kept, not erased, so going back or reload serves it again. Cleared when the browser closes.
        return new LocalDocumentRequestHandler(found->second);
    }

    bool OnSelectClientCertificate(CefRefPtr<CefBrowser> browser, bool isProxy, const CefString &host, int port,
                                   const X509CertificateList &certificates,
                                   CefRefPtr<CefSelectClientCertificateCallback> callback) override {
        id<SATBrowserDelegate> d = delegate();
        if (!d) return false;
        NSMutableArray<NSData *> *ders = [NSMutableArray array];
        for (auto &cert : certificates) {
            CefRefPtr<CefBinaryValue> der = cert->GetDEREncoded();
            NSMutableData *data = [NSMutableData dataWithLength:der ? der->GetSize() : 0];
            if (der) der->GetData(data.mutableBytes, data.length, 0);
            [ders addObject:data];
        }
        X509CertificateList list = certificates;
        [d browserView:view_ selectClientCertificateForHost:NS(host) certificates:ders completion:^(NSInteger index) {
            CefPostTask(TID_UI, base::BindOnce([](CefRefPtr<CefSelectClientCertificateCallback> cb,
                                                  X509CertificateList certs, NSInteger i) {
                cb->Select(i >= 0 && (size_t)i < certs.size() ? certs[(size_t)i] : nullptr);
            }, callback, list, index));
        }];
        return true;
    }

    void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser, TerminationStatus status, int error_code,
                                   const CefString &error_string) override {
        [delegate() browserViewRenderProcessGone:view_];
    }

    // Dialogs

    bool OnJSDialog(CefRefPtr<CefBrowser> browser, const CefString &origin_url, JSDialogType dialog_type,
                    const CefString &message_text, const CefString &default_prompt_text,
                    CefRefPtr<CefJSDialogCallback> callback, bool &suppress_message) override {
        id<SATBrowserDelegate> d = delegate();
        if (!d) return false;
        [d browserView:view_ runJSDialog:(SATJSDialogType)dialog_type message:NS(message_text)
           defaultText:NS(default_prompt_text) origin:NS(origin_url) completion:^(BOOL ok, NSString *text) {
            callback->Continue(ok, CS(text));
        }];
        return true;
    }

    bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser, const CefString &message_text, bool is_reload,
                              CefRefPtr<CefJSDialogCallback> callback) override {
        id<SATBrowserDelegate> d = delegate();
        if (!d) return false;
        [d browserView:view_ runBeforeUnloadDialog:NS(message_text) isReload:is_reload completion:^(BOOL leave) {
            callback->Continue(leave, CefString());
        }];
        return true;
    }

    bool OnFileDialog(CefRefPtr<CefBrowser> browser, FileDialogMode mode, const CefString &title,
                      const CefString &default_file_path, const std::vector<CefString> &accept_filters,
                      const std::vector<CefString> &accept_extensions,
                      const std::vector<CefString> &accept_descriptions,
                      CefRefPtr<CefFileDialogCallback> callback) override {
        id<SATBrowserDelegate> d = delegate();
        if (!d) return false;
        NSMutableArray *types = [NSMutableArray array];
        for (auto &ext : accept_extensions) [types addObject:NS(ext)];
        for (auto &filter : accept_filters) [types addObject:NS(filter)];
        [d browserView:view_ runFileDialog:(SATFileDialogMode)mode title:NS(title) defaultPath:NS(default_file_path)
           acceptTypes:types completion:^(NSArray<NSString *> *paths) {
            if (!paths) { callback->Cancel(); return; }
            std::vector<CefString> files;
            for (NSString *path in paths) files.push_back(CS(path));
            callback->Continue(files);
        }];
        return true;
    }

    // Permissions

    bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                                        const CefString &requesting_origin, uint32_t requested_permissions,
                                        CefRefPtr<CefMediaAccessCallback> callback) override {
        id<SATBrowserDelegate> d = delegate();
        if (!d) return false;
        BOOL audio = (requested_permissions & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) != 0;
        BOOL video = (requested_permissions & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) != 0;
        BOOL screen = (requested_permissions & (CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE | CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE)) != 0;
        [d browserView:view_ requestMediaAccessFrom:NS(requesting_origin) audio:audio video:video screen:screen
            completion:^(BOOL allow) {
            CefPostTask(TID_UI, base::BindOnce([](CefRefPtr<CefMediaAccessCallback> cb, uint32_t granted) {
                if (granted) cb->Continue(granted); else cb->Cancel();
            }, callback, allow ? requested_permissions : 0u));
        }];
        return true;
    }

    bool OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t prompt_id, const CefString &requesting_origin,
                                uint32_t requested_permissions, CefRefPtr<CefPermissionPromptCallback> callback) override {
        id<SATBrowserDelegate> d = delegate();
        if (!d) return false;
        [d browserView:view_ requestPermissions:requested_permissions from:NS(requesting_origin)
            completion:^(SATPermissionResult result) {
            cef_permission_request_result_t value = result == SATPermissionResultAccept ? CEF_PERMISSION_RESULT_ACCEPT
                : result == SATPermissionResultDeny ? CEF_PERMISSION_RESULT_DENY : CEF_PERMISSION_RESULT_DISMISS;
            CefPostTask(TID_UI, base::BindOnce([](CefRefPtr<CefPermissionPromptCallback> cb,
                                                  cef_permission_request_result_t v) { cb->Continue(v); }, callback, value));
        }];
        return true;
    }

    // Downloads

    bool OnBeforeDownload(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDownloadItem> download_item,
                          const CefString &suggested_name, CefRefPtr<CefBeforeDownloadCallback> callback) override {
        NSString *path = [delegate() browserView:view_ destinationForDownload:NS(suggested_name) url:NS(download_item->GetURL())];
        if (!path) return false;
        callback->Continue(CS(path), false);
        return true;
    }

    void OnDownloadUpdated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDownloadItem> download_item,
                           CefRefPtr<CefDownloadItemCallback> callback) override {
        if (download_item->IsComplete()) {
            [delegate() browserView:view_ downloadFinished:NS(download_item->GetFullPath()) success:YES];
        } else if (download_item->IsCanceled() || download_item->IsInterrupted()) {
            [delegate() browserView:view_ downloadFinished:NS(download_item->GetFullPath()) success:NO];
        }
    }

    // Context menu

    bool RunContextMenu(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefContextMenuParams> params,
                        CefRefPtr<CefMenuModel> model, CefRefPtr<CefRunContextMenuCallback> callback) override {
        id<SATBrowserDelegate> d = delegate();
        if (!d) return false;
        SATContextMenuRequest *request = [SATContextMenuRequest new];
        request.entries = Entries(model);
        request.selectionText = NS(params->GetSelectionText());
        request.linkURL = NS(params->GetLinkUrl());
        request.frameURL = NS(params->GetFrameUrl());
        request.isEditable = params->IsEditable();
        request.location = NSMakePoint(params->GetXCoord(), params->GetYCoord());
        [d browserView:view_ runContextMenu:request completion:^(NSInteger commandID) {
            if (commandID < 0) callback->Cancel();
            else callback->Continue((int)commandID, EVENTFLAG_NONE);
        }];
        return true;
    }

 private:
    __weak SATBrowserView *view_;
    IMPLEMENT_REFCOUNTING(SATClient);
};

// MARK: - SATBrowserView

@implementation SATBrowserView {
    CefRefPtr<SATClient> _client;
    CefRefPtr<CefBrowser> _browser;
    CefRefPtr<CefRegistration> _devToolsRegistration;
    BOOL _ephemeral;
    BOOL _closing;
    double _zoomLevel;
    /// DevTools messages sent before the browser accepts them (it takes them once its first document exists).
    NSMutableArray<NSData *> *_pendingDevTools;
    BOOL _devToolsAttached;
    BOOL _attachRequested;
    BOOL _flushingDevTools;
    BOOL _resizeScheduled;
}

- (instancetype)initWithFrame:(NSRect)frame ephemeral:(BOOL)ephemeral {
    if ((self = [super initWithFrame:frame])) {
        _ephemeral = ephemeral;
        _client = new SATClient(self);
        [gViews addObject:self];
    }
    return self;
}

- (void)dealloc {
    [self closeBrowser];
}

- (CefRefPtr<SATClient>)cef_client { return _client; }

/// Top-left origin, as CEF reports positions (context menus).
- (BOOL)isFlipped { return YES; }

- (void)layout {
    [super layout];
    [self fitBrowserView];
}

/// Keeps CEF's own view filling this one, and tells the browser its size changed. Chromium normally learns that from
/// its view's frame, but a view that grows back while the window doesn't (the shell closing under the page) can be
/// left painting and laying out the page at the old, smaller size, a blank strip along the edge. So every change
/// in size is also reported, on the next turn of the run loop (once per burst of changes).
- (void)setFrameSize:(NSSize)newSize {
    NSSize old = self.frame.size;
    [super setFrameSize:newSize];
    if (NSEqualSizes(old, newSize)) return;
    [self fitBrowserView];
    if (_resizeScheduled) return;
    _resizeScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_resizeScheduled = NO;
        [self fitBrowserView];
        if (self->_browser) self->_browser->GetHost()->WasResized();
    });
}

- (void)refreshSize {
    [self fitBrowserView];
    if (_browser) _browser->GetHost()->WasResized();
}

- (void)fitBrowserView {
    if (!_browser) return;
    NSView *child = (__bridge NSView *)_browser->GetHost()->GetWindowHandle();
    if (child && !NSEqualRects(child.frame, self.bounds)) child.frame = self.bounds;
}

- (BOOL)hasBrowser { return _browser != nullptr; }

- (void)createBrowser {
    if (_browser || _closing) return;
    CefWindowInfo info;
    NSRect bounds = self.bounds;
    info.SetAsChild((__bridge void *)self, CefRect(0, 0, MAX(1, (int)NSWidth(bounds)), MAX(1, (int)NSHeight(bounds))));
    info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    CefBrowserSettings settings;
    CefRefPtr<CefRequestContext> context = nullptr;
    if (_ephemeral) {
        if (!gEphemeralContext) {
            CefRequestContextSettings contextSettings;   // no cache path: kept in memory only
            gEphemeralContext = CefRequestContext::CreateContext(contextSettings, nullptr);
        }
        context = gEphemeralContext;
    }
    CefBrowserHost::CreateBrowserSync(info, _client, "about:blank", settings, nullptr, context);
}

- (void)cef_afterCreated:(CefRefPtr<CefBrowser>)browser {
    _browser = browser;
    _devToolsRegistration = browser->GetHost()->AddDevToolsMessageObserver(new DevToolsObserver(self));
    NSView *child = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
    if (child) {
        child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        child.frame = self.bounds;
    }
    if (_zoomLevel != 0) browser->GetHost()->SetZoomLevel(_zoomLevel);
    [self.delegate browserViewDidCreateBrowser:self];
}

- (void)cef_beforeClose {
    _devToolsRegistration = nullptr;
    _browser = nullptr;
    id<SATBrowserDelegate> d = self.delegate;
    [d browserViewDidClose:self];
}

- (void)cef_devTools:(const void *)message size:(size_t)size {
    NSData *data = [NSData dataWithBytes:message length:size];
    [self.delegate browserView:self devToolsMessage:data];
}

- (void)cef_devToolsAttached:(BOOL)attached {
    _devToolsAttached = attached;
    if (attached) dispatch_async(dispatch_get_main_queue(), ^{ [self flushDevTools]; });
}

/// Sends what is queued. The browser's DevTools agent attaches on the first message it is given, and that
/// message is lost to the attaching (it is either dropped or seen twice), so the agent is attached with a
/// throwaway one first (id 0, which nothing waits for) and the queue goes once it reports itself attached.
- (void)flushDevTools {
    if (!_browser || _flushingDevTools) return;
    if (!_devToolsAttached) {
        if (!_attachRequested) {
            _attachRequested = YES;
            static const char probe[] = "{\"id\":0,\"method\":\"Runtime.getIsolateId\",\"params\":{}}";
            _browser->GetHost()->SendDevToolsMessage(probe, sizeof(probe) - 1);
        }
        return;
    }
    _flushingDevTools = YES;
    while (_pendingDevTools.count) {
        NSData *message = _pendingDevTools.firstObject;
        [_pendingDevTools removeObjectAtIndex:0];
        if (!_browser->GetHost()->SendDevToolsMessage(message.bytes, message.length)) {
            [_pendingDevTools insertObject:message atIndex:0];   // not accepted now; the agent attaching retries
            break;
        }
    }
    _flushingDevTools = NO;
}

- (void)cef_stateChanged { [self.delegate browserViewStateChanged:self]; }

- (void)loadURL:(NSString *)url {
    if (!_browser) [self createBrowser];
    if (_browser) _browser->GetMainFrame()->LoadURL(CS(url));
}

- (void)loadHTML:(NSString *)html baseURL:(NSString *)baseURL {
    if (!_browser) [self createBrowser];
    if (!_browser) return;
    {
        std::lock_guard<std::mutex> guard(gLocalMutex);
        gLocalDocuments[std::make_pair(_browser->GetIdentifier(), std::string(baseURL.UTF8String ?: ""))] = html.UTF8String ?: "";
    }
    _browser->GetMainFrame()->LoadURL(CS(baseURL));
}

- (void)goBack { if (_browser) _browser->GoBack(); }
- (void)goForward { if (_browser) _browser->GoForward(); }
- (void)reload { if (_browser) _browser->Reload(); }
- (void)reloadIgnoringCache { if (_browser) _browser->ReloadIgnoreCache(); }
- (void)stopLoading { if (_browser) _browser->StopLoad(); }

- (double)zoomLevel { return _browser ? _browser->GetHost()->GetZoomLevel() : _zoomLevel; }
- (void)setZoomLevel:(double)zoomLevel {
    _zoomLevel = zoomLevel;
    if (_browser) _browser->GetHost()->SetZoomLevel(zoomLevel);
}

- (void)sendDevToolsMessage:(NSData *)message {
    if (!_pendingDevTools) _pendingDevTools = [NSMutableArray array];
    [_pendingDevTools addObject:[message copy]];
    [self flushDevTools];
}

- (void)showDevTools {
    if (!_browser) return;
    CefWindowInfo info;
    info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    CefBrowserSettings settings;
    _browser->GetHost()->ShowDevTools(info, nullptr, settings, CefPoint());
}

- (void)print { if (_browser) _browser->GetHost()->Print(); }

- (void)focusPage {
    if (!_browser) return;
    NSView *child = (__bridge NSView *)_browser->GetHost()->GetWindowHandle();
    if (child.window) [child.window makeFirstResponder:child];
    _browser->GetHost()->SetFocus(true);
}

- (void)closeBrowser {
    if (_closing) return;
    _closing = YES;
    if (_browser) _browser->GetHost()->CloseBrowser(true);
}

@end

// MARK: - App

class SATApp : public CefApp, public CefBrowserProcessHandler {
 public:
    explicit SATApp(NSDictionary<NSString *, NSString *> *switches) : switches_(switches) {}

    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }

    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        // Keep in step with the helper (Sources/SatelliteHelper/main.mm).
        registrar->AddCustomScheme(SATWebRootScheme.UTF8String,
                                   CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE |
                                   CEF_SCHEME_OPTION_CORS_ENABLED | CEF_SCHEME_OPTION_FETCH_ENABLED);
    }

    void OnBeforeCommandLineProcessing(const CefString &process_type, CefRefPtr<CefCommandLine> command_line) override {
        if (!process_type.empty()) return;
        for (NSString *key in switches_) {
            NSString *value = switches_[key];
            if (value.length) command_line->AppendSwitchWithValue(CS(key), CS(value));
            else command_line->AppendSwitch(CS(key));
        }
    }

    void OnContextInitialized() override {
        CefRegisterSchemeHandlerFactory(SATWebRootScheme.UTF8String, "", new SchemeFactory());
    }

 private:
    NSDictionary<NSString *, NSString *> *switches_;
    IMPLEMENT_REFCOUNTING(SATApp);
};

@implementation SATApplication {
    BOOL _handlingSendEvent;
    BOOL _terminating;
}

- (BOOL)isHandlingSendEvent { return _handlingSendEvent; }
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent { _handlingSendEvent = handlingSendEvent; }

- (void)sendEvent:(NSEvent *)event {
    CefScopedSendingEvent sendingEventScoper;
    [super sendEvent:event];
}

- (void)terminate:(id)sender {
    if (_terminating) return;
    id<NSApplicationDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(applicationShouldTerminate:)] &&
        [d applicationShouldTerminate:self] == NSTerminateCancel) return;
    _terminating = YES;
    // Browsers must be closed before CEF can shut down; the message loop ends once they are.
    [SATCEF closeAllBrowsers:^{ CefQuitMessageLoop(); }];
}

@end

@implementation SATCEF

static CefScopedLibraryLoader *gLoader;
static CefRefPtr<SATApp> gApp;

+ (BOOL)startWithCachePath:(NSString *)cachePath logPath:(NSString *)logPath
                  switches:(NSDictionary<NSString *, NSString *> *)switches {
    gLoader = new CefScopedLibraryLoader();
    if (!gLoader->LoadInMain()) {
        NSLog(@"Satellite: couldn't load the Chromium Embedded Framework.");
        return NO;
    }
    gAllClosed = [NSMutableArray array];
    gViews = [NSHashTable weakObjectsHashTable];

    NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
    std::vector<std::string> storage;
    for (NSString *arg in args) storage.push_back(arg.UTF8String);
    std::vector<char *> argv;
    for (auto &arg : storage) argv.push_back(arg.data());
    CefMainArgs mainArgs((int)argv.size(), argv.data());

    CefSettings settings;
    settings.no_sandbox = false;
    settings.persist_session_cookies = true;
    settings.log_severity = LOGSEVERITY_WARNING;
    CefString(&settings.root_cache_path) = CS(cachePath);
    CefString(&settings.cache_path) = CS([cachePath stringByAppendingPathComponent:@"Default"]);
    CefString(&settings.log_file) = CS(logPath);
    gApp = new SATApp(switches);
    return CefInitialize(mainArgs, settings, gApp, nullptr);
}

+ (void)runMessageLoop { CefRunMessageLoop(); }

+ (void)doMessageLoopWork { CefDoMessageLoopWork(); }

+ (void)shutdown {
    gEphemeralContext = nullptr;
    CefShutdown();
    delete gLoader;
    gLoader = nullptr;
}

+ (NSString *)chromiumVersion {
    return [NSString stringWithFormat:@"%d.%d.%d.%d", CHROME_VERSION_MAJOR, CHROME_VERSION_MINOR, CHROME_VERSION_BUILD, CHROME_VERSION_PATCH];
}

+ (void)closeAllBrowsers:(void (^)(void))completion {
    if (gBrowserCount == 0) { completion(); return; }
    [gAllClosed addObject:[completion copy]];
    for (SATBrowserView *view in gViews.allObjects) [view closeBrowser];
}

+ (void)setSchemeHandler:(id<SATSchemeHandler>)handler {
    std::lock_guard<std::mutex> guard(gSchemeMutex);
    gSchemeHandler = handler;
}

class CookieCollector : public CefCookieVisitor {
 public:
    explicit CookieCollector(void (^completion)(NSArray *)) : completion_(completion), list_([NSMutableArray array]) {}
    ~CookieCollector() override {
        NSArray *list = [list_ copy];
        void (^completion)(NSArray *) = completion_;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(list); });
    }
    bool Visit(const CefCookie &cookie, int count, int total, bool &deleteCookie) override {
        NSMutableDictionary *entry = [@{
            @"name": NS(CefString(&cookie.name)), @"value": NS(CefString(&cookie.value)),
            @"domain": NS(CefString(&cookie.domain)), @"path": NS(CefString(&cookie.path)),
            @"secure": @(cookie.secure != 0), @"httpOnly": @(cookie.httponly != 0),
        } mutableCopy];
        if (cookie.has_expires) {
            // Microseconds since 1601-01-01 (Windows epoch) -> seconds since 1970.
            entry[@"expires"] = @((double)cookie.expires.val / 1e6 - 11644473600.0);
        }
        @synchronized(list_) { [list_ addObject:entry]; }
        return true;
    }
 private:
    void (^completion_)(NSArray *);
    NSMutableArray *list_;
    IMPLEMENT_REFCOUNTING(CookieCollector);
};

class DeleteCallback : public CefDeleteCookiesCallback {
 public:
    explicit DeleteCallback(void (^completion)(NSInteger)) : completion_(completion) {}
    void OnComplete(int num_deleted) override {
        void (^completion)(NSInteger) = completion_;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(num_deleted); });
    }
 private:
    void (^completion_)(NSInteger);
    IMPLEMENT_REFCOUNTING(DeleteCallback);
};

+ (void)cookiesForURL:(NSString *)url completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> *))completion {
    CefRefPtr<CefCookieManager> manager = CefCookieManager::GetGlobalManager(nullptr);
    if (!manager) { completion(@[]); return; }
    CefRefPtr<CookieCollector> visitor = new CookieCollector(completion);
    bool started = url ? manager->VisitUrlCookies(CS(url), true, visitor) : manager->VisitAllCookies(visitor);
    (void)started;   // when it can't start, the visitor is released at once and reports an empty list
}

+ (void)deleteCookiesForURL:(NSString *)url completion:(void (^)(NSInteger))completion {
    CefRefPtr<CefCookieManager> manager = CefCookieManager::GetGlobalManager(nullptr);
    if (!manager) { completion(0); return; }
    if (!manager->DeleteCookies(url ? CS(url) : CefString(), CefString(), new DeleteCallback(completion))) completion(0);
}

@end
