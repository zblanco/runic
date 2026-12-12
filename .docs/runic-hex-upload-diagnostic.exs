# Workaround for :closed during Hex's progress-streamed docs upload.
# Run from the repository root after `mix docs --warnings-as-errors`:
#   mix run --no-start .docs/runic-hex-upload-diagnostic.exs
# Add --publish to upload docs for the version currently in mix.exs.
# Uses Hex's internal APIs; validated originally with Hex 2.5.3.

unless System.argv() in [[], ["--publish"]] do
  Mix.raise("Usage: mix run --no-start .docs/runic-hex-upload-diagnostic.exs [--publish]")
end

# mix run can prune archive and OTP application paths that are not project deps.
:code.root_dir()
|> List.to_string()
|> Path.join("lib/*/ebin")
|> Path.wildcard()
|> Enum.each(&Code.prepend_path/1)

Hex |> :code.which() |> Path.dirname() |> Code.prepend_path()
Hex.start()

Code.ensure_loaded!(:http_util)
:http_util.timestamp()

project = Mix.Project.config()
name = project |> Keyword.fetch!(:app) |> to_string()
version = Keyword.fetch!(project, :version)

unless name == "runic", do: Mix.raise("This script is restricted to Runic")
unless File.regular?("doc/index.html"), do: Mix.raise("Build docs first with mix docs")

files =
  Path.wildcard("doc/**")
  |> Enum.filter(&File.regular?/1)
  |> Enum.map(&{&1 |> Path.relative_to("doc") |> String.to_charlist(), File.read!(&1)})

{:ok, tarball} = :mix_hex_tarball.create_docs(files)
IO.puts("Target: #{name} #{version}")
IO.puts("Docs archive: #{byte_size(tarball)} compressed bytes, #{length(files)} files")

if System.argv() == ["--publish"] do
  config = Hex.API.Client.build_config(nil, [])

  unless config.api_url == "https://hex.pm/api" do
    Mix.raise("Expected the standard Hex API endpoint")
  end

  path = "packages/#{name}/releases/#{version}/docs"
  headers = Map.put(config.http_headers, "expect", "100-continue")
  config = %{config | http_headers: headers, http_adapter: {Hex.HTTP, %{}}}

  result =
    Hex.Auth.with_api(:write, config, fn authenticated_config ->
      :mix_hex_api.post(authenticated_config, path, {"application/octet-stream", tarball})
    end)

  case result do
    {:ok, {status, _headers, _body}} when status in 200..299 ->
      IO.puts("Documentation published successfully: HTTP #{status}")

    {:ok, {status, _headers, body}} ->
      IO.puts("Upload rejected: HTTP #{status}")
      IO.inspect(body, label: "Server response")
      System.halt(1)

    {:error, reason} ->
      IO.inspect(reason, label: "Transport/auth error")
      System.halt(1)
  end
else
  IO.puts("Local validation only; no authentication or upload attempted.")
end
