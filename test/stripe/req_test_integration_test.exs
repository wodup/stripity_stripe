defmodule Stripe.ReqTestIntegrationTest do
  @moduledoc """
  Exercises the way consuming applications are expected to stub Stripe in their
  own test suites, by pointing `:req_options` at `Req.Test`.

  Synchronous, because `:req_options` is global configuration.
  """

  use Stripe.StripeCase

  setup do
    put_req_options(plug: {Req.Test, Stripe.API})
    :ok
  end

  test "a stubbed response is converted into a Stripe struct" do
    Req.Test.expect(Stripe.API, fn conn ->
      Req.Test.json(conn, %{"id" => "cus_123", "object" => "customer", "livemode" => false})
    end)

    assert {:ok, %Stripe.Customer{id: "cus_123", livemode: false}} =
             Stripe.Customer.retrieve("cus_123")
  end

  test "the stub receives the request the library would have sent" do
    Req.Test.expect(Stripe.API, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/v1/customers"
      assert Enum.into(conn.req_headers, %{})["authorization"] == "Bearer sk_test_123"

      Req.Test.json(conn, %{"id" => "cus_456", "object" => "customer"})
    end)

    assert {:ok, %Stripe.Customer{id: "cus_456"}} =
             Stripe.Customer.create(%{email: "test@example.com"})
  end

  test "a read is sent as a GET, carrying its params in the query string" do
    Req.Test.expect(Stripe.API, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/v1/customers"
      assert conn.query_string == "limit=3"

      Req.Test.json(conn, %{"object" => "list", "data" => [], "has_more" => false})
    end)

    assert {:ok, %Stripe.List{data: []}} = Stripe.Customer.list(%{limit: 3})
  end

  test "a stubbed error response is converted into a Stripe.Error" do
    Req.Test.expect(Stripe.API, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("request-id", "req_123")
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(404, ~s({"error": {"type": "invalid_request_error"}}))
    end)

    assert {:error, %Stripe.Error{source: :stripe, request_id: "req_123"} = error} =
             Stripe.Customer.retrieve("cus_nope")

    assert error.extra.http_status == 404
  end

  test "a transport failure is converted into a network Stripe.Error" do
    put_retry_config(max_attempts: 0)

    Req.Test.expect(Stripe.API, fn conn ->
      Req.Test.transport_error(conn, :econnrefused)
    end)

    assert {:error, %Stripe.Error{source: :network, code: :network_error} = error} =
             Stripe.Customer.retrieve("cus_123")

    assert error.extra.http_reason == :econnrefused
  end

  test "a retryable transport failure is retried" do
    put_retry_config(max_attempts: 1, base_backoff: 1, max_backoff: 1)

    Req.Test.expect(Stripe.API, fn conn ->
      Req.Test.transport_error(conn, :econnrefused)
    end)

    Req.Test.expect(Stripe.API, fn conn ->
      Req.Test.json(conn, %{"id" => "cus_123", "object" => "customer"})
    end)

    assert {:ok, %Stripe.Customer{id: "cus_123"}} = Stripe.Customer.retrieve("cus_123")
  end

  test "a file upload is sent as a well formed multipart request" do
    path = Path.join(System.tmp_dir!(), "stripity_stripe_upload_test.txt")
    File.write!(path, "dispute evidence")
    on_exit(fn -> File.rm(path) end)

    Req.Test.expect(Stripe.API, fn conn ->
      assert ["multipart/form-data; boundary=" <> _] =
               Plug.Conn.get_req_header(conn, "content-type")

      conn = Plug.Parsers.call(conn, Plug.Parsers.init(parsers: [:multipart], pass: ["*/*"]))

      assert conn.params["purpose"] == "dispute_evidence"
      assert %Plug.Upload{filename: "stripity_stripe_upload_test.txt"} = conn.params["file"]
      assert File.read!(conn.params["file"].path) == "dispute evidence"

      Req.Test.json(conn, %{"id" => "file_123", "object" => "file"})
    end)

    assert {:ok, %Stripe.FileUpload{id: "file_123"}} =
             Stripe.FileUpload.create(%{file: path, purpose: "dispute_evidence"})
  end

  test "compression is requested, and a gzip response is decompressed before decoding" do
    body = Jason.encode!(%{"id" => "cus_123", "object" => "customer"})

    Req.Test.expect(Stripe.API, fn conn ->
      # Req advertises every encoding it can decode, which varies with its
      # version and the OTP release, so assert gzip is among them rather than
      # that it is the only one.
      assert [encodings] = Plug.Conn.get_req_header(conn, "accept-encoding")
      assert encodings =~ "gzip"

      conn
      |> Plug.Conn.put_resp_header("content-encoding", "gzip")
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, :zlib.gzip(body))
    end)

    assert {:ok, %Stripe.Customer{id: "cus_123"}} = Stripe.Customer.retrieve("cus_123")
  end

  test "a redirect is surfaced rather than followed" do
    Req.Test.stub(Stripe.API, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "https://example.com/elsewhere")
      |> Plug.Conn.send_resp(302, "")
    end)

    assert {:error, %Stripe.Error{extra: %{http_status: 302}}} =
             Stripe.Customer.retrieve("cus_123")
  end

  describe "retries" do
    test "a 429 is retried, reusing the same idempotency key" do
      put_retry_config(max_attempts: 1, base_backoff: 1, max_backoff: 1)
      test_pid = self()

      Req.Test.expect(Stripe.API, fn conn ->
        send(test_pid, {:attempt, idempotency_key(conn)})
        Plug.Conn.send_resp(conn, 429, ~s({"error": {"type": "rate_limit_error"}}))
      end)

      Req.Test.expect(Stripe.API, fn conn ->
        send(test_pid, {:attempt, idempotency_key(conn)})
        Req.Test.json(conn, %{"id" => "cus_123", "object" => "customer"})
      end)

      assert {:ok, %Stripe.Customer{id: "cus_123"}} = Stripe.Customer.create(%{})

      assert_received {:attempt, first_key}
      assert_received {:attempt, second_key}

      assert is_binary(first_key)
      assert first_key == second_key
    end

    test "a 409 is retried" do
      put_retry_config(max_attempts: 1, base_backoff: 1, max_backoff: 1)
      test_pid = self()

      Req.Test.expect(Stripe.API, fn conn ->
        send(test_pid, :attempt)
        Plug.Conn.send_resp(conn, 409, ~s({"error": {"type": "invalid_request_error"}}))
      end)

      Req.Test.expect(Stripe.API, fn conn ->
        send(test_pid, :attempt)
        Req.Test.json(conn, %{"id" => "cus_123", "object" => "customer"})
      end)

      assert {:ok, %Stripe.Customer{}} = Stripe.Customer.create(%{})

      assert_received :attempt
      assert_received :attempt
    end

    test "retrying gives up at max_attempts and returns the last response" do
      put_retry_config(max_attempts: 2, base_backoff: 1, max_backoff: 1)
      test_pid = self()

      Req.Test.stub(Stripe.API, fn conn ->
        send(test_pid, :attempt)
        Plug.Conn.send_resp(conn, 429, ~s({"error": {"type": "rate_limit_error"}}))
      end)

      assert {:error, %Stripe.Error{extra: %{http_status: 429}}} = Stripe.Customer.create(%{})

      # Attempts 0 and 1 retry, attempt 2 gives up: three requests in total.
      assert_received :attempt
      assert_received :attempt
      assert_received :attempt
      refute_received :attempt
    end

    test "a 500 is retried" do
      put_retry_config(max_attempts: 1, base_backoff: 1, max_backoff: 1)
      test_pid = self()

      Req.Test.expect(Stripe.API, fn conn ->
        send(test_pid, {:attempt, idempotency_key(conn)})
        Plug.Conn.send_resp(conn, 500, ~s({"error": {"type": "api_error"}}))
      end)

      Req.Test.expect(Stripe.API, fn conn ->
        send(test_pid, {:attempt, idempotency_key(conn)})
        Req.Test.json(conn, %{"id" => "cus_123", "object" => "customer"})
      end)

      assert {:ok, %Stripe.Customer{}} = Stripe.Customer.create(%{})

      assert_received {:attempt, first_key}
      assert_received {:attempt, second_key}
      assert first_key == second_key
    end

    test "Stripe-Should-Retry false suppresses a retry that would otherwise happen" do
      put_retry_config(max_attempts: 3, base_backoff: 1, max_backoff: 1)
      test_pid = self()

      Req.Test.stub(Stripe.API, fn conn ->
        send(test_pid, :attempt)

        conn
        |> Plug.Conn.put_resp_header("stripe-should-retry", "false")
        |> Plug.Conn.send_resp(429, ~s({"error": {"type": "rate_limit_error"}}))
      end)

      assert {:error, %Stripe.Error{extra: %{http_status: 429}}} = Stripe.Customer.create(%{})

      assert_received :attempt
      refute_received :attempt
    end

    test "Stripe-Should-Retry true forces a retry that would otherwise not happen" do
      put_retry_config(max_attempts: 1, base_backoff: 1, max_backoff: 1)
      test_pid = self()

      Req.Test.expect(Stripe.API, fn conn ->
        send(test_pid, :attempt)

        conn
        |> Plug.Conn.put_resp_header("stripe-should-retry", "true")
        |> Plug.Conn.send_resp(400, ~s({"error": {"type": "invalid_request_error"}}))
      end)

      Req.Test.expect(Stripe.API, fn conn ->
        send(test_pid, :attempt)
        Req.Test.json(conn, %{"id" => "cus_123", "object" => "customer"})
      end)

      assert {:ok, %Stripe.Customer{}} = Stripe.Customer.create(%{})

      assert_received :attempt
      assert_received :attempt
    end

    test "Retry-After is honoured over the computed backoff, and capped" do
      # A backoff long enough that the test would visibly stall if it were used,
      # and a cap low enough that an oversized Retry-After cannot stall either.
      put_retry_config(
        max_attempts: 1,
        base_backoff: 30_000,
        max_backoff: 30_000,
        max_retry_after: 5
      )

      Req.Test.expect(Stripe.API, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "600")
        |> Plug.Conn.send_resp(503, ~s({"error": {"type": "api_error"}}))
      end)

      Req.Test.expect(Stripe.API, fn conn ->
        Req.Test.json(conn, %{"id" => "cus_123", "object" => "customer"})
      end)

      {elapsed_us, result} = :timer.tc(fn -> Stripe.Customer.create(%{}) end)

      assert {:ok, %Stripe.Customer{}} = result
      assert elapsed_us < 1_000_000
    end

    test "a non retryable status is not retried" do
      put_retry_config(max_attempts: 3, base_backoff: 1, max_backoff: 1)
      test_pid = self()

      Req.Test.stub(Stripe.API, fn conn ->
        send(test_pid, :attempt)
        Plug.Conn.send_resp(conn, 400, ~s({"error": {"type": "invalid_request_error"}}))
      end)

      assert {:error, %Stripe.Error{extra: %{http_status: 400}}} = Stripe.Customer.create(%{})

      assert_received :attempt
      refute_received :attempt
    end
  end

  defp idempotency_key(conn) do
    conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
  end

  defp put_retry_config(config), do: put_env(:retries, config)
end
