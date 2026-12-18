import Config

config :mix_service, message: System.fetch_env!("TINFOIL_SERVICE_MESSAGE")
