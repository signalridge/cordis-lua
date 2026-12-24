# Changelog

All notable changes to cordis-lua will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.4](https://github.com/signalridge/cordis-lua/compare/v1.0.3...v1.0.4) (2026-12-24)


### Dependencies

* **actions:** bump the actions group across 1 directory with 2 updates ([#64](https://github.com/signalridge/cordis-lua/issues/64)) ([40949df](https://github.com/signalridge/cordis-lua/commit/40949df92de0f9ad25fdab85f1f70f4f23b2417f))

## [1.0.3](https://github.com/signalridge/cordis-lua/compare/v1.0.2...v1.0.3) (2026-12-20)


### Bug Fixes

* resolve audit issues [#54](https://github.com/signalridge/cordis-lua/issues/54)-[#61](https://github.com/signalridge/cordis-lua/issues/61) (fiber lifecycle, update, logger, proto, cleanup) ([#62](https://github.com/signalridge/cordis-lua/issues/62)) ([b22c5c1](https://github.com/signalridge/cordis-lua/commit/b22c5c12866ed2ec27d7f98922a0a01b1a116119))

## [1.0.2](https://github.com/signalridge/cordis-lua/compare/v1.0.1...v1.0.2) (2026-12-02)


### Bug Fixes

* **loader:** join in-flight fiber disposal in Entry:_dispose ([#47](https://github.com/signalridge/cordis-lua/issues/47)) ([11a73f9](https://github.com/signalridge/cordis-lua/commit/11a73f9ffcfe524b9aa0896be99e5e014b5240a8))

## [1.0.1](https://github.com/signalridge/cordis-lua/compare/v1.0.0...v1.0.1) (2026-12-02)


### Bug Fixes

* isolate update consistency, fiber disposal error clearing, and logger cycle guards ([#6](https://github.com/signalridge/cordis-lua/issues/6)) ([52ecf89](https://github.com/signalridge/cordis-lua/commit/52ecf89a6a05ae06d5a460ca134ae48d6709b53c))
* preserve lifecycle, registry, and loader disposal consistency ([#36](https://github.com/signalridge/cordis-lua/issues/36)) ([02feb42](https://github.com/signalridge/cordis-lua/commit/02feb4284d82d545ddd2968ae127d404238c9836))
* resolve P2 correctness, cancellation, cache, and loader defects ([#38](https://github.com/signalridge/cordis-lua/issues/38)) ([5222b52](https://github.com/signalridge/cordis-lua/commit/5222b529fbc1e5eec5eeaca365170dee06a795f8))


### Dependencies

* **actions:** bump the actions group with 2 updates ([292b70e](https://github.com/signalridge/cordis-lua/commit/292b70eeebaa47f4fff455aa32674c74df39c5dd))

## 1.0.0 (2026-11-24)

### Features

* Initial public release of cordis-lua for Lua 5.5: context tree, fibers with effect cleanup, dependency-tracked services, timers, loader, and standalone coroutine scheduler.
