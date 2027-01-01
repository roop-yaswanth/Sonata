# Third-party notices for Sonata 1.6.2

The [MIT license](LICENSE) applies to Sonata’s original work. Dependencies remain subject to the terms below. Keep the applicable copyright notices, licenses and source access with redistributed copies. Alternative licenses listed with OR are alternatives. AND denotes cumulative terms for different parts.

In Finder, choose **Show Package Contents** on Sonata.app and open **Contents → Resources → Notices** for these documents. The bundled runtime, package metadata and encoder also retain their own notices in **Contents → Resources → Bridge**.

## Audio encoder

[JOCForge 1.3.0](https://github.com/chyinan/JOCForge/releases/tag/v1.3.0) is a separate executable distributed under the [Apache License 2.0](Source/Legal/JOCForge/LICENSE). Sonata invokes the upstream macOS arm64 executable without modifying it. The [upstream third-party notices](Source/Legal/JOCForge/THIRD_PARTY_NOTICES.md) identify Rust dependencies and their licenses. See [Rust license files](Source/Legal/Rust) for additional texts collected from crates.io for JOCForge and orjson. Dependency inventories may include build tools or targets absent from this Mac executable.

## Runtime and native components

- [CPython 3.13.17](https://www.python.org/downloads/release/python-31317/) includes the [PSF license and historical terms](Source/Legal/Python.txt) and [third-party license documentation](Source/Legal/Python-license.rst). Copyright (c) 2001–2024 Python Software Foundation. All Rights Reserved. See the supplied license for earlier copyright holders. Sonata packages a subset of the standard library as bytecode, selects arm64 binaries, relocates library paths and signs the packaged binaries locally.
- [OpenSSL 3.5.9](https://github.com/openssl/openssl/tree/openssl-3.5.9) supplies libssl and libcrypto under the [Apache License 2.0](Source/Legal/OpenSSL.txt). Copyright The OpenSSL Project Authors and contributors. These libraries are also packaged for arm64 with local load paths and signatures.
- lxml includes libxml2 2.14.6 and libxslt 1.1.43. Its [additional notices](Source/Legal/Python/lxml-6.2.1/licenses/LICENSES.txt) describe component exceptions. The aiohttp notices include llhttp. The [orjson component inventory](Source/Legal/Python/orjson-3.13.0/sboms/orjson.cyclonedx.json) accompanies its license files.
- macOS supplies the system frameworks used by the app and driver. Their respective owners retain all rights.

## Python packages

The table records the 20 distributions in this build, including indirect dependencies. Package links point to the corresponding upstream versions. Sonata compiles Python modules to bytecode and omits development and test files.

| Package | Version | License | Notices |
| --- | --- | --- | --- |
| [aiohappyeyeballs](https://pypi.org/project/aiohappyeyeballs/2.7.1/) | 2.7.1 | PSF-2.0 | [Files](Source/Legal/Python/aiohappyeyeballs-2.7.1) |
| [aiohttp](https://pypi.org/project/aiohttp/3.14.5/) | 3.14.5 | Apache-2.0 AND MIT | [Files](Source/Legal/Python/aiohttp-3.14.5) |
| [aiosignal](https://pypi.org/project/aiosignal/1.4.0/) | 1.4.0 | Apache-2.0 | [Files](Source/Legal/Python/aiosignal-1.4.0) |
| [aiosonos](https://pypi.org/project/aiosonos/0.5.2/) | 0.5.2 | Apache-2.0 | [Files](Source/Legal/Python/aiosonos-0.5.2) |
| [appdirs](https://pypi.org/project/appdirs/1.4.4/) | 1.4.4 | MIT | [Files](Source/Legal/Python/appdirs-1.4.4) |
| [attrs](https://pypi.org/project/attrs/26.2.0/) | 26.2.0 | MIT | [Files](Source/Legal/Python/attrs-26.2.0) |
| [certifi](https://pypi.org/project/certifi/2026.11.20/) | 2026.11.20 | MPL-2.0 | [Files](Source/Legal/Python/certifi-2026.11.20) |
| [charset-normalizer](https://pypi.org/project/charset-normalizer/3.5.3/) | 3.5.3 | MIT | [Files](Source/Legal/Python/charset-normalizer-3.5.3) |
| [frozenlist](https://pypi.org/project/frozenlist/1.8.0/) | 1.8.0 | Apache-2.0 | [Files](Source/Legal/Python/frozenlist-1.8.0) |
| [idna](https://pypi.org/project/idna/3.22/) | 3.22 | BSD-3-Clause | [Files](Source/Legal/Python/idna-3.22) |
| [ifaddr](https://pypi.org/project/ifaddr/0.2.0/) | 0.2.0 | MIT | [Files](Source/Legal/Python/ifaddr-0.2.0) |
| [lxml](https://pypi.org/project/lxml/6.2.1/) | 6.2.1 | BSD-3-Clause and component notices | [Files](Source/Legal/Python/lxml-6.2.1) |
| [multidict](https://pypi.org/project/multidict/7.3.0/) | 7.3.0 | Apache-2.0 | [Files](Source/Legal/Python/multidict-7.3.0) |
| [orjson](https://pypi.org/project/orjson/3.13.0/) | 3.13.0 | MPL-2.0 AND (Apache-2.0 OR MIT) | [Files](Source/Legal/Python/orjson-3.13.0) |
| [propcache](https://pypi.org/project/propcache/0.5.4/) | 0.5.4 | Apache-2.0 | [Files](Source/Legal/Python/propcache-0.5.4) |
| [requests](https://pypi.org/project/requests/2.34.2/) | 2.34.2 | Apache-2.0 | [Files](Source/Legal/Python/requests-2.34.2) |
| [soco](https://pypi.org/project/soco/0.33.4/) | 0.33.4 | MIT | [Files](Source/Legal/Python/soco-0.33.4) |
| [urllib3](https://pypi.org/project/urllib3/2.8.1/) | 2.8.1 | MIT | [Files](Source/Legal/Python/urllib3-2.8.1) |
| [xmltodict](https://pypi.org/project/xmltodict/1.1.1/) | 1.1.1 | MIT | [Files](Source/Legal/Python/xmltodict-1.1.1) |
| [yarl](https://pypi.org/project/yarl/1.25.1/) | 1.25.1 | Apache-2.0 | [Files](Source/Legal/Python/yarl-1.25.1) |

## Mozilla Public License source availability

The [MPL 2.0](Source/Legal/MPL-2.0.txt) applies to covered portions of certifi and orjson. You may access and use the covered source under its own license. This release includes the unmodified upstream source distributions used for reference, at no additional charge. Sonata makes no source edits to these packages. Obtain the archives in the app under **Contents → Resources → Notices → Legal → Sources**, in the release notices, or from the upstream project links above.

| Source archive | SHA-256 |
| --- | --- |
| [certifi-2026.11.20.tar.gz](Source/Legal/Sources/certifi-2026.11.20.tar.gz) | `af1cb240a8133f105aa52684a3a3258339d7f2fd0bd4e2812698ff5cf5588c4e` |
| [orjson-3.13.0.tar.gz](Source/Legal/Sources/orjson-3.13.0.tar.gz) | `d1de5eb04485110c5da4c657e49168995d55e076b1ce60f1a042e254f4186c4f` |

## Product names and rights

Apple, Apple Music, AirPlay and macOS are marks of Apple Inc. Sonos and Era 300 identify Sonos products. Dolby, Dolby Atmos and Dolby Digital Plus are marks of Dolby Laboratories. Names identify compatibility or formats. No endorsement, partnership or certification is claimed.

Sonata’s MIT license does not grant rights to trademarks, music, subscription services or third-party patents. The encoder’s open-source license and included patent grant have their own scope. Neither these notices nor a player’s format badge establish patent clearance or a Dolby product license. Assess additional permissions for your intended distribution and jurisdiction. Respect applicable service terms and content rights.
