## 2026-12-01, Server metadata for local monitors and menu bar (#1059)

Added three backwards-compatible, non-secret metadata fields for local monitors
such as `GanymedeMenuBar.app` (tlockney/ganymede-ui#1089):

- **`GET /api/status` runtime summary (`ganymede-api`, `ganymede-server`).**
  Added optional `ganymede_version`, `mcp_mode` (`"off"`, `"read_only"`,
  `"edit_only"`, `"full"`), and `tailscale` (`enabled`, `allow_count`,
  `whois`) to `StatusModel` alongside the existing Jupyter keys. No tokens,
  credentials, or individual tailnet login names are ever serialized.
- **Provider kernel marker (`ganymede-kernel-host`, `ganymede-api`).** Added
  `KernelProcess::is_provider` (returning `true` only for `Origin::Provider`
  in `RegisteredKernels`) and optional `KernelModel.provider`
  (`skip_serializing_if = "Option::is_none"`), so `/api/kernels` and
  `/api/sessions` emit `"provider": true` only for `[kernel_providers]`
  kernels and omit the field for OS subprocess and embedded app kernels.
- **`ganymede serve --role <role>` (`ganymede-server`).** Added an optional,
  CLI-only `--role` flag (`[A-Za-z0-9_-]{1,64}`, rejected in `ganymede.toml`
  so manual CLI servers sharing the config file do not inherit a service role)
  that writes `"role"` into `jpserver-<pid>.json` and omits it when unset.
