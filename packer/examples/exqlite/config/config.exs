import Config

# Compile the bundled SQLite amalgamation locally instead of downloading a NIF.
config :exqlite, force_build: true
