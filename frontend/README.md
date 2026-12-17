# Frontend

`FinanceApp/` will hold the SwiftUI iPhone app (Phase 3): MVVM with domain and data layers,
GRDB/SQLite for offline-first storage, URLSession + async/await networking, and Keychain and
Face ID for security.

The Xcode project is created in Phase 3. It talks to the backend only through the contract in
`backend/api/openapi.yaml`.
