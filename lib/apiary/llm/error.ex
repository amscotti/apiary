defmodule Apiary.LLM.Error do
  @moduledoc "Human-readable text for provider errors. Returns nil for anything else."

  @spec describe(term()) :: String.t() | nil
  def describe(:timeout), do: "turn timed out"
  def describe(:empty_stream), do: "provider returned an empty stream"
  def describe(:incomplete_stream), do: "provider stream ended unexpectedly"
  def describe({:stream_error, _}), do: "provider returned a stream error"
  def describe({:http, status, _}), do: "provider returned HTTP #{status}"
  def describe({:transport, _}), do: "network error"
  def describe(:missing_api_key), do: "missing API key"
  def describe(:missing_base_url), do: "missing provider base URL"
  def describe({:exception, _}), do: "provider client error"
  def describe(_other), do: nil

  @doc "True when retrying the LLM request after a short backoff may succeed."
  @spec retryable?(term()) :: boolean()
  def retryable?({:http, status, _}) when status in [408, 425, 429] or status >= 500, do: true
  def retryable?({:transport, _}), do: true
  def retryable?(:timeout), do: true
  def retryable?(:empty_stream), do: true
  def retryable?(:incomplete_stream), do: true
  def retryable?(_other), do: false

  @doc "True when the failure is an auth/billing/config error that retries will never fix."
  @spec auth_error?(term()) :: boolean()
  def auth_error?({:http, status, _}) when status in [401, 402, 403], do: true
  def auth_error?(:missing_api_key), do: true
  def auth_error?(:missing_base_url), do: true
  def auth_error?(_other), do: false
end
