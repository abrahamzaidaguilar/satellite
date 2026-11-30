// CEFKit: a small Objective-C face on the Chromium Embedded Framework (CEF) for Satellite's Swift code.
//
// Only what Satellite needs is exposed. Everything that touches a page's scripts (user scripts, isolated worlds,
// message handlers, evaluating code in a frame) goes through the Chrome DevTools Protocol, which this layer
// passes through as raw JSON (`sendDevToolsMessage:` / `browserView:devToolsMessage:`); the Swift side speaks it.

#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// The custom scheme extension web roots are served from. Registered in every process (the helper too).
extern NSString *const SATWebRootScheme;

/// The NSApplication subclass CEF needs: it tracks whether an event is being sent, and closes every browser
/// before quitting. Satellite's own application class subclasses this.
@interface SATApplication : NSApplication
@end

// MARK: - Requests to the app

@interface SATPopupRequest : NSObject
@property (nonatomic, readonly, copy) NSString *url;
@property (nonatomic, readonly, copy) NSString *frameName;
@property (nonatomic, readonly) BOOL userGesture;
/// The page asked for a pop-up window (window.open with features), not a tab.
@property (nonatomic, readonly) BOOL isPopup;
/// Cmd-click and the like: open without switching to it.
@property (nonatomic, readonly) BOOL inBackground;
@property (nonatomic, readonly) BOOL hasX, hasY, hasWidth, hasHeight;
@property (nonatomic, readonly) double x, y, width, height;
@end

@interface SATMenuEntry : NSObject
@property (nonatomic, readonly, copy) NSString *title;
@property (nonatomic, readonly) NSInteger commandID;
@property (nonatomic, readonly) BOOL isSeparator;
@property (nonatomic, readonly) BOOL isEnabled;
@property (nonatomic, readonly) BOOL isChecked;
@property (nonatomic, readonly, copy, nullable) NSArray<SATMenuEntry *> *submenu;
@end

@interface SATContextMenuRequest : NSObject
@property (nonatomic, readonly, copy) NSArray<SATMenuEntry *> *entries;
@property (nonatomic, readonly, copy) NSString *selectionText;
@property (nonatomic, readonly, copy) NSString *linkURL;
@property (nonatomic, readonly, copy) NSString *frameURL;
@property (nonatomic, readonly) BOOL isEditable;
/// Where the menu was asked for, in the browser view's coordinates (top-left origin).
@property (nonatomic, readonly) NSPoint location;
@end

/// A request for a `satellite-ext://` resource. Safe to use from any thread; answer once with
/// `respondWithStatus:...`, then send the body with `appendData:` and `finish`, or call `fail`.
@interface SATSchemeTask : NSObject
@property (nonatomic, readonly, copy) NSString *url;
@property (nonatomic, readonly, copy) NSString *method;
@property (nonatomic, readonly, copy) NSDictionary<NSString *, NSString *> *headers;
/// The address of the page the request belongs to (the request's own address for a page itself).
@property (nonatomic, readonly, copy) NSString *mainDocumentURL;
@property (nonatomic, readonly) BOOL isCancelled;
- (void)respondWithStatus:(NSInteger)status statusText:(NSString *)statusText
                 mimeType:(NSString *)mimeType headers:(NSDictionary<NSString *, NSString *> *)headers
                   length:(int64_t)length;
- (void)appendData:(NSData *)data;
- (void)finish;
@end

@protocol SATSchemeHandler <NSObject>
/// Called on a background thread.
- (void)startTask:(SATSchemeTask *)task;
@end

// MARK: - Browser view

@class SATBrowserView;

typedef NS_ENUM(NSInteger, SATJSDialogType) {
    SATJSDialogTypeAlert = 0,
    SATJSDialogTypeConfirm = 1,
    SATJSDialogTypePrompt = 2,
};

typedef NS_ENUM(NSInteger, SATFileDialogMode) {
    SATFileDialogModeOpen = 0,
    SATFileDialogModeOpenMultiple = 1,
    SATFileDialogModeOpenFolder = 2,
    SATFileDialogModeSave = 3,
};

typedef NS_ENUM(NSInteger, SATPermissionResult) {
    SATPermissionResultAccept = 0,
    SATPermissionResultDeny = 1,
    SATPermissionResultDismiss = 2,
};

/// Everything is called on the main thread.
@protocol SATBrowserDelegate <NSObject>
/// The browser exists (also for pop-ups CEF created), so DevTools messages can be sent.
- (void)browserViewDidCreateBrowser:(SATBrowserView *)view;
- (void)browserViewDidClose:(SATBrowserView *)view;
- (void)browserViewStateChanged:(SATBrowserView *)view;
- (void)browserViewDidCommitMainFrame:(SATBrowserView *)view;
- (void)browserViewDidFinishMainFrame:(SATBrowserView *)view status:(NSInteger)status;
- (void)browserView:(SATBrowserView *)view didFailLoadWithCode:(NSInteger)code text:(NSString *)text
                url:(NSString *)url mainFrame:(BOOL)mainFrame;
/// NO cancels the navigation.
- (BOOL)browserView:(SATBrowserView *)view shouldNavigateTo:(NSString *)url mainFrame:(BOOL)mainFrame
        userGesture:(BOOL)userGesture redirect:(BOOL)redirect;
/// A view for a page that asked for a new window, which CEF then fills; nil cancels it.
- (nullable SATBrowserView *)browserView:(SATBrowserView *)view createPopup:(SATPopupRequest *)request;
/// Cmd-click, middle-click and the like: a new tab with no opener, which the app loads itself. YES when handled.
- (BOOL)browserView:(SATBrowserView *)view openInNewTab:(SATPopupRequest *)request;
- (void)browserView:(SATBrowserView *)view devToolsMessage:(NSData *)message;
- (void)browserViewRenderProcessGone:(SATBrowserView *)view;

- (void)browserView:(SATBrowserView *)view runJSDialog:(SATJSDialogType)type message:(NSString *)message
        defaultText:(NSString *)defaultText origin:(NSString *)origin
         completion:(void (^)(BOOL ok, NSString *_Nullable text))completion;
- (void)browserView:(SATBrowserView *)view runBeforeUnloadDialog:(NSString *)message isReload:(BOOL)isReload
         completion:(void (^)(BOOL leave))completion;
- (void)browserView:(SATBrowserView *)view runFileDialog:(SATFileDialogMode)mode title:(NSString *)title
        defaultPath:(NSString *)defaultPath acceptTypes:(NSArray<NSString *> *)acceptTypes
         completion:(void (^)(NSArray<NSString *> *_Nullable paths))completion;
- (void)browserView:(SATBrowserView *)view requestMediaAccessFrom:(NSString *)origin audio:(BOOL)audio
              video:(BOOL)video screen:(BOOL)screen completion:(void (^)(BOOL allow))completion;
- (void)browserView:(SATBrowserView *)view requestPermissions:(uint32_t)permissions from:(NSString *)origin
         completion:(void (^)(SATPermissionResult result))completion;
/// Where to save a download; nil cancels it.
- (nullable NSString *)browserView:(SATBrowserView *)view destinationForDownload:(NSString *)suggestedName
                               url:(NSString *)url;
- (void)browserView:(SATBrowserView *)view downloadFinished:(NSString *)path success:(BOOL)success;
/// DER-encoded certificates; answer with the index of the one to send, or -1 for none.
- (void)browserView:(SATBrowserView *)view selectClientCertificateForHost:(NSString *)host
       certificates:(NSArray<NSData *> *)certificates completion:(void (^)(NSInteger index))completion;
/// Answer with the command of an entry, or -1 when the menu was dismissed or the app handled the choice itself.
- (void)browserView:(SATBrowserView *)view runContextMenu:(SATContextMenuRequest *)request
         completion:(void (^)(NSInteger commandID))completion;
@end

@interface SATBrowserView : NSView
@property (nonatomic, weak, nullable) id<SATBrowserDelegate> delegate;
/// Ephemeral browsers keep nothing on disk and share no cookies with the others.
- (instancetype)initWithFrame:(NSRect)frame ephemeral:(BOOL)ephemeral NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)frame NS_UNAVAILABLE;

@property (nonatomic, readonly) BOOL hasBrowser;
/// Creates the browser (blank) right away; `browserViewDidCreateBrowser:` follows before this returns.
- (void)createBrowser;
@property (nonatomic, readonly, copy, nullable) NSString *url;
@property (nonatomic, readonly, copy, nullable) NSString *title;
@property (nonatomic, readonly) BOOL isLoading;
@property (nonatomic, readonly) BOOL canGoBack;
@property (nonatomic, readonly) BOOL canGoForward;
/// Chromium's zoom level: the factor is 1.2^level.
@property (nonatomic) double zoomLevel;

- (void)loadURL:(NSString *)url;
/// Shows `html` as the document at `baseURL` (an http(s) address the page then has as its origin). The request
/// for that address is answered locally, once, and never reaches the network.
- (void)loadHTML:(NSString *)html baseURL:(NSString *)baseURL;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)reloadIgnoringCache;
- (void)stopLoading;
- (void)sendDevToolsMessage:(NSData *)message;
- (void)showDevTools;
- (void)print;
/// Fits the browser to this view now and tells it its size may have changed (after the views around it moved).
- (void)refreshSize;
- (void)focusPage;
/// Closes the browser for good.
- (void)closeBrowser;
@end

// MARK: - Engine

@interface SATCEF : NSObject
/// Loads the framework and starts CEF. `switches` go on Chromium's command line (empty value for a bare switch).
+ (BOOL)startWithCachePath:(NSString *)cachePath logPath:(NSString *)logPath
                  switches:(NSDictionary<NSString *, NSString *> *)switches;
/// Runs the app until `quit`; NSApp.run() inside.
+ (void)runMessageLoop;
/// Does pending engine work once. Only for the checks in Tests/, which pump the run loop themselves instead of
/// `runMessageLoop`.
+ (void)doMessageLoopWork;
+ (void)shutdown;
@property (class, nonatomic, readonly) NSString *chromiumVersion;
/// Closes every browser, then calls `completion` (right away if there are none).
+ (void)closeAllBrowsers:(void (^)(void))completion;
+ (void)setSchemeHandler:(id<SATSchemeHandler>)handler;
/// Cookies of the persistent profile, each `{name, value, domain, path, secure, httpOnly, expires?}`;
/// all of them when `url` is nil.
+ (void)cookiesForURL:(nullable NSString *)url completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> *cookies))completion;
/// Deletes the persistent profile's cookies for `url` (all when nil).
+ (void)deleteCookiesForURL:(nullable NSString *)url completion:(void (^)(NSInteger deleted))completion;
@end

NS_ASSUME_NONNULL_END
