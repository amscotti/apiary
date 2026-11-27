defmodule ApiaryWeb.MarkdownTest do
  use ExUnit.Case, async: true

  alias ApiaryWeb.Markdown

  defp to_html(input) do
    case Markdown.render(input) do
      "" -> ""
      {:safe, iodata} -> IO.iodata_to_binary(iodata)
    end
  end

  test "renders nil cleanly" do
    assert to_html(nil) == ""
  end

  test "renders tables without dropping the first row and handles spaced alignment separators" do
    md = """
    | Metric | Value | Notes |
    | :--- | ---: | :---: |
    | Latency | 12ms | p50 |
    | Throughput | 900rps | steady |
    """

    html = to_html(md)

    assert html =~ "<th>Metric</th><th>Value</th><th>Notes</th>"
    assert html =~ "<td>Latency</td><td>12ms</td><td>p50</td>"
    assert html =~ "<td>Throughput</td><td>900rps</td><td>steady</td>"
  end

  test "handles header-only markdown tables without crashing" do
    md = """
    | Col A | Col B |
    | --- | --- |
    """

    html = to_html(md)
    assert html =~ "<th>Col A</th><th>Col B</th>"
    assert html =~ "<tbody></tbody>"
  end

  test "renders blockquotes and preserves inline formatting" do
    md = """
    > **Goal:** Benchmark all endpoints.
    > Keep `latency` under 50ms.
    """

    html = to_html(md)
    assert html =~ "<blockquote><p><strong>Goal:</strong> Benchmark all endpoints.<br>"
    assert html =~ "Keep <code>latency</code> under 50ms.</p></blockquote>"
  end

  test "escapes HTML inside paragraphs, blockquotes, and table cells" do
    md = """
    > <script>alert(1)</script>

    | Payload | Result |
    | --- | --- |
    | <img src=x onerror=alert(1)> | blocked |
    """

    html = to_html(md)
    refute html =~ "<script>"
    refute html =~ "<img "
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert html =~ "&lt;img src=x onerror=alert(1)&gt;"
  end

  test "renders headings, lists, code fences, and safe https links" do
    md = """
    # Report

    - First **item**
    - [Spec](https://example.com/spec)

    ```
    > literal inside fence
    ```
    """

    html = to_html(md)
    assert html =~ "<h3>Report</h3>"
    assert html =~ "<ul><li>First <strong>item</strong></li>"

    assert html =~
             ~s(<a href="https://example.com/spec" target="_blank" rel="noopener noreferrer">Spec</a>)

    assert html =~ "<pre><code>&gt; literal inside fence</code></pre>"
  end
end
