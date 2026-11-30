// Satellite Helper: the executable of Chromium's subprocesses (renderer, GPU, network, utilities). It is copied into
// the five "Satellite Helper (...).app" bundles in Satellite.app/Contents/Frameworks, as CEF expects on macOS.

#include "include/cef_app.h"
#include "include/cef_sandbox_mac.h"
#include "include/wrapper/cef_library_loader.h"

namespace {

class HelperApp : public CefApp {
 public:
    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        // Keep in step with SATApp in Sources/CEFKit/CEFKit.mm.
        registrar->AddCustomScheme("satellite-ext", CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE |
                                                    CEF_SCHEME_OPTION_CORS_ENABLED | CEF_SCHEME_OPTION_FETCH_ENABLED);
    }
    IMPLEMENT_REFCOUNTING(HelperApp);
};

}  // namespace

int main(int argc, char *argv[]) {
    // Subprocesses run sandboxed: the sandbox starts before anything else is loaded.
    CefScopedSandboxContext sandbox;
    if (!sandbox.Initialize(argc, argv)) return 1;

    CefScopedLibraryLoader library;
    if (!library.LoadInHelper()) return 1;

    CefMainArgs args(argc, argv);
    CefRefPtr<HelperApp> app = new HelperApp();
    return CefExecuteProcess(args, app, nullptr);
}
