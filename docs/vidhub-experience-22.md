# Baka 0.2.10 / build 22: VidHub-inspired playback experience (first step)

- Keep existing package, signer, download, offline frame export and NPU integration.
- Auto-paginated poster wall, duplicate-page protection, account/session-local bounded artwork cache, resume carousel using existing local playback history.
- Normal network playback now has a maximum 64 MiB forward buffer and 16 MiB backward buffer; low-memory and local-file limits unchanged. The underlying source remains original quality. No claim of measured real-device improvement yet.
- Emby authentication identity remains Baka. 401/403 clears visible catalog artwork and does not silently retry with another client identity. Private source package was a protected DEX wrapper; VidHub internals cannot be verified from it.
- No spoofing or authorization bypass. Server-side 403 remains unresolved until confirmed with the service; playback and connection are separate concerns.
- Planned follow-up: UI detail/video gesture parity based on actual reference behavior; test picture-in-picture, disk caching, seek latency, HDR, subtitle/audio switching, and true startup time on the user's phone before claiming equivalence.

