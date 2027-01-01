# Frontend: Moneta for iPhone

`Moneta/` is the SwiftUI iPhone app (MVP). It talks to the Go API only through the contract in
[`backend/api/openapi.yaml`](../backend/api/openapi.yaml).

- **Stack:** Swift, SwiftUI, MVVM (`@Observable` view models), Swift Concurrency, URLSession,
  Keychain, Swift Charts. iOS 17+. No third-party dependencies.
- **Online-only for the MVP** (D28): every screen reads the real API. GRDB/SQLite offline sync
  (A11, A12) comes after the MVP.
- **Money** is `Int64` minor units everywhere (`Core/Money`); user input is parsed to cents with
  integer arithmetic only.

## Layout

```
Moneta/
  Moneta.xcodeproj           Hand-maintained; folders are "synchronized groups" (Xcode 16+),
                             so new .swift files are picked up without editing the project.
  Moneta/
    App/                     Entry point, root routing (auth vs main), tab bar, shared AppData
    Core/Networking/         APIClient (actor; single-flight token refresh), MonetaAPI (typed endpoints), errors
    Core/Auth/               Keychain token store, installation ID, SessionStore, idempotency keys
    Core/Money/              Exact parsing/formatting of minor units
    Domain/                  Codable models and request bodies mirroring the OpenAPI schemas
    DesignSystem/            Theme, cards, amount text, buttons, empty/error/loading states
    Features/                Auth, Dashboard, Accounts, Transactions, Categories, Profile
  MonetaTests/               Unit tests (money, decoding, API client with a URLProtocol stub)
  MonetaIntegrationTests/    Live-API tests (skipped unless MONETA_API_URL is set)
```

## Run in the simulator

1. Start the backend (from `backend/`): `make db-up`, `make migrate-up`, `make run`
   (listens on `127.0.0.1:8090`).
2. Open `frontend/Moneta/Moneta.xcodeproj` in Xcode 16 or later, choose the **Moneta** scheme and
   an iPhone simulator, and press Run.

The simulator reaches the Mac's `127.0.0.1`, which is the app's default server.

## Change the server address

On the sign-in screen, tap the server icon (top right), enter an address such as
`http://192.168.1.20:8090` and tap **Test connection**, then **Save**. The value is stored in
UserDefaults (`apiBaseURL`). Profile (Home → avatar) shows the current server.

## Run on a physical iPhone

1. **Signing:** in Xcode select the *Moneta* target → *Signing & Capabilities* → choose your
   team (a free Apple ID works for personal devices). `DEVELOPMENT_TEAM` is intentionally empty
   in the project. If the bundle ID `dev.moneta.Moneta` is taken for your team, change it there.
2. **Expose the API on your LAN:** run the backend with `HTTP_ADDR=0.0.0.0:8090 make run`
   (the default `127.0.0.1` binding is unreachable from the phone). Allow incoming connections
   if macOS asks. Only do this on a trusted network: the dev API is plain HTTP.
3. Find the Mac's LAN IP: `ipconfig getifaddr en0`.
4. Connect the iPhone (same Wi-Fi), enable Developer Mode on it, select it as the run
   destination and press Run. On first launch iOS asks for local-network access: allow it.
5. In the app, set the server to `http://<mac-ip>:8090` (see above) and sign in.

**App Transport Security.** `Info.plist` sets `NSAllowsLocalNetworking` (plain HTTP to
`localhost`/`.local`) *and* `NSAllowsArbitraryLoads`, because `NSAllowsLocalNetworking` does not
cover raw LAN IP addresses such as `192.168.x.x`, which is how a phone reaches the dev API. This
is a development-only setting: remove `NSAllowsArbitraryLoads` before any TestFlight or App
Store build, when the API is served over HTTPS (A14).

## Tests

Unit tests (no server needed):

```sh
xcodebuild test -project frontend/Moneta/Moneta.xcodeproj -scheme Moneta \
  -destination 'platform=iOS Simulator,name=Iphone 14pro' -only-testing:MonetaTests
```

Integration tests against a running API (each run registers a fresh user):

```sh
# backend running on 127.0.0.1:8090 (see above)
TEST_RUNNER_MONETA_API_URL=http://127.0.0.1:8090 xcodebuild test \
  -project frontend/Moneta/Moneta.xcodeproj -scheme Moneta \
  -destination 'platform=iOS Simulator,name=Iphone 14pro' -only-testing:MonetaIntegrationTests
```

`xcodebuild` forwards `TEST_RUNNER_`-prefixed variables to the test process with the prefix
stripped. In Xcode, add `MONETA_API_URL` under *Edit Scheme → Test → Arguments → Environment
Variables* (don't commit that change). Without it the integration tests are reported as skipped. Use any installed iPhone simulator name (`xcrun simctl list devices`).

Device build check without signing:

```sh
xcodebuild build -project frontend/Moneta/Moneta.xcodeproj -scheme Moneta \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```
