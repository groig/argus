defmodule Argus.OAuth.TokenRateLimiter do
  @moduledoc false
  use GenServer

  @limit 60
  @window_seconds 60

  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def check(ip), do: GenServer.call(__MODULE__, {:check, ip})

  @impl true
  def init(windows) do
    schedule_cleanup()
    {:ok, windows}
  end

  @impl true
  def handle_call({:check, ip}, _from, windows) do
    now = System.monotonic_time(:second)

    case Map.get(windows, ip) do
      {expires_at, count} when expires_at > now and count >= @limit ->
        {:reply, {:limited, expires_at - now}, windows}

      {expires_at, count} when expires_at > now ->
        {:reply, :allow, Map.put(windows, ip, {expires_at, count + 1})}

      _ ->
        {:reply, :allow, Map.put(windows, ip, {now + @window_seconds, 1})}
    end
  end

  @impl true
  def handle_info(:cleanup, windows) do
    now = System.monotonic_time(:second)
    schedule_cleanup()
    {:noreply, Map.reject(windows, fn {_ip, {expires_at, _count}} -> expires_at <= now end)}
  end

  defp schedule_cleanup, do: Process.send_after(self(), :cleanup, :timer.seconds(@window_seconds))
end
