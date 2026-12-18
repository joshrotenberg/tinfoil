defmodule MixService do
  use Application

  @impl true
  def start(_type, _args) do
    IO.puts("mix ready #{System.pid()} #{Application.fetch_env!(:mix_service, :message)}")
    Supervisor.start_link([], strategy: :one_for_one)
  end
end
