# Libraries built into the packaged Python and its packages

The runtime's Python (python-build-standalone `cpython-3.11.15+20260414-aarch64-apple-darwin-install_only_stripped`,
SHA-256 pinned in scripts/build_dictation_runtime.sh) links these libraries into `libpython3.11.dylib`
(found by their version strings in that file, 2026-11-07). zlib, ncurses, libedit, uuid and
CoreFoundation come from macOS itself. The build copies this folder into the runtime's
`LICENSES/python-components/`.

| Library | Version | License | Text here | Fetched from |
|---|---|---|---|---|
| CPython and the software it incorporates (expat, libffi, libmpdec, SipHash, …) | 3.11.15 | PSF-2.0 and the notices in the file | `cpython-3.11-license.rst` | https://raw.githubusercontent.com/python/cpython/v3.11.15/Doc/license.rst |
| OpenSSL | 3.5.6 | Apache-2.0 | `openssl-3.5-LICENSE.txt` | https://raw.githubusercontent.com/openssl/openssl/openssl-3.5.6/LICENSE.txt |
| SQLite | 3.50.4 | Public domain | — | https://sqlite.org/copyright.html |
| expat | 2.6.3 | MIT | in `cpython-3.11-license.rst` | — |
| libffi | 3.4.x | MIT | `libffi-LICENSE` | https://raw.githubusercontent.com/libffi/libffi/v3.4.6/LICENSE |
| mpdecimal (libmpdec) | 4.0.0 | BSD-2-Clause | in `cpython-3.11-license.rst` | — |
| XZ Utils (liblzma) | 5.x | 0BSD | `xz-COPYING` | https://raw.githubusercontent.com/tukaani-project/xz/v5.8.1/COPYING |
| bzip2 (libbzip2) | 1.0.8 | bzip2-1.0.6 (BSD-style) | `bzip2-LICENSE` | https://sourceware.org/git/?p=bzip2.git;a=blob_plain;f=LICENSE;hb=bzip2-1.0.8 |
| ONNX Runtime (inside the sherpa-onnx-core wheel, `sherpa_onnx/lib/libonnxruntime.dylib`; the build checks the version) | 1.28.2 | MIT, plus its third-party notices | `onnxruntime-LICENSE`, `onnxruntime-ThirdPartyNotices.txt` | https://raw.githubusercontent.com/microsoft/onnxruntime/v1.28.2/LICENSE and …/ThirdPartyNotices.txt |
