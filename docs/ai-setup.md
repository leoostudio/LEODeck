# Connect and troubleshoot AI providers

[LEO Deck](../README.md) · [简体中文](ai-setup.zh-CN.md)

Read [Evidence and privacy](ai.md) first. Online tests send synthetic requests and may incur provider charges.

[Providers](#choose-a-provider) · [Codex CLI](#detect-and-test-codex-cli) · [API keys](#custom-services-and-keys) · [Troubleshooting](#sign-in-network-and-validation-issues) · [Claude Code](#claude-code) · [Offline CLI](#offline-cli)

## Choose a provider

In **Settings → AI Assistant → Connected CLI**, choose a detected Codex CLI or Claude Code installation and select **Test & Set Global Default**. The test sends synthetic data using the CLI's existing sign-in. Codex can reuse file or macOS Keychain credentials. Renew an expired terminal session with `codex login`. **Model API** offers presets for DeepSeek, OpenAI, Google Gemini, OpenRouter, Z.ai, Zhipu BigModel, and SiliconFlow. **Offline CLI** runs a local model in a network-disabled sandbox.

Choose **Test only** to check a connection and its evidence references without switching providers, even with AI Assistant off. After a successful test, choose **Set as global default** or, with a cluster selected, **Apply to this cluster**. Both reuse the test result. In **Model API**, choose a preset or **Custom** to start a draft. Use **Saved APIs** to load a saved profile. Online tests can consume quota. Changing the API address clears any newly entered key. Only the exact saved address can reuse its key. The default OpenAI and Gemini presets request a JSON schema. DeepSeek, Z.ai, BigModel and SiliconFlow request a JSON object. When Chat Completions is selected, OpenRouter, custom addresses and changed models use basic requests.

## Detect and test Codex CLI

On first use, LEO Deck prefers a signed Codex installation. Check the selected path if several versions are installed. Only clicking the test button sends a sample. The footer shows progress, elapsed time and the result. Codex must support `exec --output-schema`. LEO Deck validates diagnoses and citations locally before activation. Cancelling or failing a test keeps the previous provider. **Retry Diagnosis** sends a new sample. **Retry Save** only persists the verified configuration. A change before saving requires a fresh test. During diagnosis an updated Codex at the selected entry must pass fresh signature, capability and login checks before sending.

Open **Codex settings and troubleshooting** to run local checks without model requests, view suggested fixes and copy a sanitized report. **Test network** sends an anonymous HEAD request to `https://chatgpt.com/robots.txt` or the selected custom base. Model access and citations still need a diagnosis test.

## Follow Codex configuration

Choose **Follow Codex configuration**, official OpenAI, custom Codex or Model API under **Model service**. New setups try Follow first. Saved connections retain their selection. Review the target, model and credential source before testing. Choosing a draft sends no request.

- Follow reads simple settings for the active provider in `config.toml` under the selected `CODEX_HOME`. It can reuse a provider-specific `experimental_bearer_token`, a matching exported `PROVIDER_API_KEY` visible to the app, or a unique saved key for the same address. Requests recheck the service and credential source and refresh the model, reasoning effort and provider-specific key.
- Confirm that a shared variable or an API-key-only `auth.json` belongs to the displayed endpoint before authorizing it. These bindings require new approval after key rotation. Files containing ChatGPT tokens cannot be authorized. If only iTerm2 can see the variable, use terminal authorization below without copying the key.
- HTTP works with a CDX-323 warning. Cleartext can expose the key and content. Prefer HTTPS. HTTP requests reject redirects and HTTPS is never automatically downgraded by the app.
- For CDX-319 check exported variables. For 320 verify key ownership. For 321 choose Follow again and review the new target. For 322 use a dedicated service key. For 324 check rotation and reauthorize. For 325 check duplicate settings, multiple saved keys or conflicting terminal addresses. For a custom provider, set `base_url` in its own section and remove the top-level `openai_base_url`.

## Custom services and keys

- Custom Codex requires a streaming Responses provider, an HTTP or HTTPS base such as `https://gateway.example.com/v1`, a model and a separate key. For HTTPS only the signed CLI model process receives the key in its environment. HTTP uses a one-time loopback relay and gives the CLI a temporary authorization code. No official credentials, shell hooks, auth commands or arbitrary headers are imported. Choose **Set as global default** after testing to save the profile as your default.
- Model API supports Responses and Chat Completions. It uses non-streaming JSON by default. You can enable streaming for HTTPS services that support SSE. Confirm the full endpoint and protocol, then test and save separately. Requests never automatically switch protocol or provider.
- Enter a key, reuse a saved key for the same address, or authorize a two-minute terminal transfer of a specific exported `*_API_KEY` variable. Check the host and variable before typing `YES` in iTerm2. The command contains no secret. This separate encrypted channel fills the draft. Saving stores the key in Keychain.
- For CDX-312 through CDX-318 check service credentials, protocol, endpoint, model access, missing key, changed address or incompatible configuration respectively.

Full, local and anonymous network tests keep separate results. Running a local or network check preserves the full test error and recovery advice. Test again after editing the connection draft.

## Sign-in, network and validation issues

- **Standalone installs**. Discovery inspects native releases in `~/.codex/packages/standalone/releases/` and merges PATH aliases for the same executable. For a custom `CODEX_HOME`, import terminal settings or select `bin/codex` manually. After an update, rescan and select the current signed release if CDX-311 appears.
- **Local sign-in passed but model authentication failed (CDX-302)**. Try a real request in iTerm2 with the same executable and credentials directory. If both fail, run `codex login`. Otherwise compare the sign-in method, service and proxy. CDX-309 indicates a terminal key variable and CDX-310 signals a custom service. Settings import excludes keys. Authorize the selected custom service separately. For CDX-305 or CDX-308, renew the session in Terminal or sign in separately. Keep file permissions unchanged.
- **Works only in iTerm2**. Choose **Import from terminal** and run the two-minute, single-use command in your signed-in terminal. Review the executable, `CODEX_HOME`, proxy and certificate paths before applying the draft. The helper resolves PATH entries and known package layouts. It never runs aliases, functions or startup scripts or imports API keys.
- **Sign-in failed**. Check `codex login status` and the authentication folder. Choose file, Keychain, Codex auto storage or a separate device login if your account permits it. Device sign-in uses the official site and a dedicated Keychain identity. In-memory credentials cannot be shared across processes. Terminal credentials on disk are read-only. Renew them in Terminal if refresh fails. Keychain and auto modes retain the real home identity. The CLI can open an existing `installation_id` for read/write after verifying that it is a user-owned regular file containing a UUID with no other hard links. Only a separate sign-in can create this identifier in its dedicated folder.
- **Network or TLS failed**. Automatic detection uses static system proxies. PAC scripts, password-bearing proxy URLs and custom authentication commands are excluded. Configure a static address or trusted PEM bundle when needed. Select the bundle again if it changes. Verify the endpoint and protocol of each custom service.
- **Model responded but validation failed**. Review the CDX code and recommendations and check the model’s structured output capabilities. Retrying a diagnosis may use quota.

## Claude Code

Claude Code requires a signed native build with `--json-schema`. When `auth status` is unavailable, the sample diagnosis checks sign-in. If your session expires, open Claude Code in Terminal and run `/login`.

## Offline CLI

Enter one offline argument per line, without shell quotes. Use `{model}` or `--model={model}` for the selected GGUF file. The executable must accept the request on standard input and write one diagnosis JSON object to standard output. Send diagnostic logs to standard error.
