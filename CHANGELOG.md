# [0.20.0](https://github.com/camunda/d8ctl/compare/v0.19.0...v0.20.0) (2026-12-27)


### Features

* variadic last positional for x-cli extension operations ([#70](https://github.com/camunda/d8ctl/issues/70)) ([12e50b0](https://github.com/camunda/d8ctl/commit/12e50b05f90c0daa7371d8a9cb65fc4ce02e4826)), closes [#69](https://github.com/camunda/d8ctl/issues/69)

# [0.19.0](https://github.com/camunda/d8ctl/compare/v0.18.1...v0.19.0) (2026-12-26)


### Features

* send NANO_AGENT_ID as X-Nano-Agent-Id on extension operations ([#68](https://github.com/camunda/d8ctl/issues/68)) ([5b31716](https://github.com/camunda/d8ctl/commit/5b31716129ad3bf05718e83566a56633687775b0))

## [0.18.1](https://github.com/camunda/d8ctl/compare/v0.18.0...v0.18.1) (2026-12-22)


### Bug Fixes

* accept a list of fields and dotted paths in x-idempotency-key ([#65](https://github.com/camunda/d8ctl/issues/65)) ([c6e7067](https://github.com/camunda/d8ctl/commit/c6e7067074fd5fd62ee5b4b99c999cd31384498b)), closes [#64](https://github.com/camunda/d8ctl/issues/64)

# [0.18.0](https://github.com/camunda/d8ctl/compare/v0.17.1...v0.18.0) (2026-12-22)


### Features

* **output:** --output table, columns from an x-cli spec hint ([#56](https://github.com/camunda/d8ctl/issues/56)) ([a17cd6a](https://github.com/camunda/d8ctl/commit/a17cd6ab1979aebc3004099a62904274c1dcf5d8)), closes [#44](https://github.com/camunda/d8ctl/issues/44)

## [0.17.1](https://github.com/camunda/d8ctl/compare/v0.17.0...v0.17.1) (2026-12-22)


### Bug Fixes

* avoid the segfault at exit under the SDK I/O thread ([#62](https://github.com/camunda/d8ctl/issues/62)) ([e7f71d1](https://github.com/camunda/d8ctl/commit/e7f71d1df3d63052a633fce8c7b2068d9f520f83)), closes [#60](https://github.com/camunda/d8ctl/issues/60)

# [0.17.0](https://github.com/camunda/d8ctl/compare/v0.16.1...v0.17.0) (2026-12-22)


### Features

* safe retry for x-idempotency-key operations ([#57](https://github.com/camunda/d8ctl/issues/57)) ([bd057ef](https://github.com/camunda/d8ctl/commit/bd057ef417f50cc0510513fdc80fc10b64ab4529)), closes [#42](https://github.com/camunda/d8ctl/issues/42)

## [0.16.1](https://github.com/camunda/d8ctl/compare/v0.16.0...v0.16.1) (2026-12-22)


### Bug Fixes

* ignore unknown x-cli keys in runtime extension specs ([#59](https://github.com/camunda/d8ctl/issues/59)) ([89500de](https://github.com/camunda/d8ctl/commit/89500de8b72c92ef96e1fe47970306c8414ec130)), closes [#58](https://github.com/camunda/d8ctl/issues/58)

# [0.16.0](https://github.com/camunda/d8ctl/compare/v0.15.0...v0.16.0) (2026-12-22)


### Features

* add d8 as a short alias for d8ctl ([#55](https://github.com/camunda/d8ctl/issues/55)) ([e223210](https://github.com/camunda/d8ctl/commit/e22321011dab2cbcf2431fda5e25dce7f7b1ba03)), closes [#5](https://github.com/camunda/d8ctl/issues/5)

# [0.15.0](https://github.com/camunda/d8ctl/compare/v0.14.0...v0.15.0) (2026-12-17)


### Features

* curl | sh install script ([#53](https://github.com/camunda/d8ctl/issues/53)) ([c836cfd](https://github.com/camunda/d8ctl/commit/c836cfdbeb0c0d8ff99fe762886c3463f25939d3)), closes [#3](https://github.com/camunda/d8ctl/issues/3)

# [0.14.0](https://github.com/camunda/d8ctl/compare/v0.13.1...v0.14.0) (2026-12-01)


### Features

* read cluster command names from bundler metadata ([#51](https://github.com/camunda/d8ctl/issues/51)) ([d5d247d](https://github.com/camunda/d8ctl/commit/d5d247d3a7d2173e4f404518caab6b0089ad4c19)), closes [#50](https://github.com/camunda/d8ctl/issues/50)

## [0.13.1](https://github.com/camunda/d8ctl/compare/v0.13.0...v0.13.1) (2026-11-30)


### Bug Fixes

* link Linux release binaries against glibc 2.31 ([#49](https://github.com/camunda/d8ctl/issues/49)) ([a3b375c](https://github.com/camunda/d8ctl/commit/a3b375c37b3328d10947983b36b4647bd0d5c00d))

# [0.13.0](https://github.com/camunda/d8ctl/compare/v0.12.0...v0.13.0) (2026-11-25)


### Features

* agent-native catalog --json and complete --json; spec examples as hints ([#48](https://github.com/camunda/d8ctl/issues/48)) ([3a0c28b](https://github.com/camunda/d8ctl/commit/3a0c28be67a4614ede061cd91fd5051c941e750c)), closes [#46](https://github.com/camunda/d8ctl/issues/46)

# [0.12.0](https://github.com/camunda/d8ctl/compare/v0.11.2...v0.12.0) (2026-11-24)


### Features

* typed path and query parameters (type, description, enum, default) ([#40](https://github.com/camunda/d8ctl/issues/40)) ([3a3606f](https://github.com/camunda/d8ctl/commit/3a3606fa03491e15109fbd95cb10c5aa4440e454)), closes [#39](https://github.com/camunda/d8ctl/issues/39)

## [0.11.2](https://github.com/camunda/d8ctl/compare/v0.11.1...v0.11.2) (2026-11-22)


### Bug Fixes

* **retry:** CLI-sized retry window for flaky links ([#30](https://github.com/camunda/d8ctl/issues/30)) ([5439736](https://github.com/camunda/d8ctl/commit/543973661f5104c1715949e7243287964b723ff4)), closes [#29](https://github.com/camunda/d8ctl/issues/29)

## [0.11.1](https://github.com/camunda/d8ctl/compare/v0.11.0...v0.11.1) (2026-11-22)


### Bug Fixes

* require one shape of oneOf request bodies before sending ([#37](https://github.com/camunda/d8ctl/issues/37)) ([cc2986d](https://github.com/camunda/d8ctl/commit/cc2986db1e7ae6078a929eeb526be5b0fd20bd06)), closes [#36](https://github.com/camunda/d8ctl/issues/36)

# [0.11.0](https://github.com/camunda/d8ctl/compare/v0.10.0...v0.11.0) (2026-11-21)


### Features

* shell completion for bash, zsh, fish and PowerShell ([#35](https://github.com/camunda/d8ctl/issues/35)) ([538556b](https://github.com/camunda/d8ctl/commit/538556b58bbc551aabd116802db8a6f379f47493)), closes [#34](https://github.com/camunda/d8ctl/issues/34)

# [0.10.0](https://github.com/camunda/d8ctl/compare/v0.9.2...v0.10.0) (2026-11-21)


### Features

* **release:** publish to npm as @camunda8/d8ctl ([#33](https://github.com/camunda/d8ctl/issues/33)) ([f9ef6bf](https://github.com/camunda/d8ctl/commit/f9ef6bffa5838e1af716285d0a5c86aee7abc8fb))

## [0.9.2](https://github.com/camunda/d8ctl/compare/v0.9.1...v0.9.2) (2026-11-21)


### Bug Fixes

* **release:** binaries report the version they are released as; add windows-amd64 ([#31](https://github.com/camunda/d8ctl/issues/31)) ([8224132](https://github.com/camunda/d8ctl/commit/822413297ab36a27c3e03d5d2b22556f6d91b61c)), closes [#18](https://github.com/camunda/d8ctl/issues/18) [#14](https://github.com/camunda/d8ctl/issues/14)

## [0.9.1](https://github.com/camunda/d8ctl/compare/v0.9.0...v0.9.1) (2026-11-21)


### Bug Fixes

* retry extension spec downloads; --fields prints only named envelope fields ([#27](https://github.com/camunda/d8ctl/issues/27)) ([d6e16cd](https://github.com/camunda/d8ctl/commit/d6e16cd1752d2d0a7b7d09c7a4b793a335384f4a))

# [0.9.0](https://github.com/camunda/d8ctl/compare/v0.8.1...v0.9.0) (2026-11-21)


### Features

* **extensions:** profile-relative extensions follow the selected profile ([#26](https://github.com/camunda/d8ctl/issues/26)) ([56b132c](https://github.com/camunda/d8ctl/commit/56b132c16d561a5c7b3bc9e1553adf0d510cc1d1)), closes [#25](https://github.com/camunda/d8ctl/issues/25)

## [0.8.1](https://github.com/camunda/d8ctl/compare/v0.8.0...v0.8.1) (2026-11-21)


### Bug Fixes

* **help:** keep full field descriptions for --help --json ([#24](https://github.com/camunda/d8ctl/issues/24)) ([4e92086](https://github.com/camunda/d8ctl/commit/4e9208606d546044191a9fe0e76317becdd43cfd)), closes [#23](https://github.com/camunda/d8ctl/issues/23)

# [0.8.0](https://github.com/camunda/d8ctl/compare/v0.7.2...v0.8.0) (2026-11-20)


### Features

* --fields response field selection on every command ([#22](https://github.com/camunda/d8ctl/issues/22)) ([273441b](https://github.com/camunda/d8ctl/commit/273441b2f35490bc709bfe6fe2741115d3324029)), closes [#21](https://github.com/camunda/d8ctl/issues/21)

## [0.7.2](https://github.com/camunda/d8ctl/compare/v0.7.1...v0.7.2) (2026-11-20)


### Bug Fixes

* no escaped slashes in dry-run previews, profiles.json or extension manifests ([#20](https://github.com/camunda/d8ctl/issues/20)) ([00df068](https://github.com/camunda/d8ctl/commit/00df068cafeaa647b4d587e22e491ee3ccb7b3cb)), closes [#16](https://github.com/camunda/d8ctl/issues/16) [#16](https://github.com/camunda/d8ctl/issues/16)

## [0.7.1](https://github.com/camunda/d8ctl/compare/v0.7.0...v0.7.1) (2026-11-20)


### Bug Fixes

* **extensions:** accept the nwf spec (command groups, object unions, brief listings) ([#19](https://github.com/camunda/d8ctl/issues/19)) ([df7a8e1](https://github.com/camunda/d8ctl/commit/df7a8e1a951ed2446f4e66c2b9b96a3397136957)), closes [nano-ide#617](https://github.com/nano-ide/issues/617) [#12](https://github.com/camunda/d8ctl/issues/12)

# [0.7.0](https://github.com/camunda/d8ctl/compare/v0.6.2...v0.7.0) (2026-11-20)


### Features

* agent output contract (structured errors, exit codes, compact JSON, JSON help) ([#17](https://github.com/camunda/d8ctl/issues/17)) ([8d0f0a9](https://github.com/camunda/d8ctl/commit/8d0f0a9045a9abe917db736c8138e3d9195bbab9)), closes [#16](https://github.com/camunda/d8ctl/issues/16)

## [0.6.2](https://github.com/camunda/d8ctl/compare/v0.6.1...v0.6.2) (2026-11-20)


### Bug Fixes

* **deps:** D SDK 11.0.0-alpha.12 (native WinHTTP on Windows) ([#18](https://github.com/camunda/d8ctl/issues/18)) ([a1b0b9e](https://github.com/camunda/d8ctl/commit/a1b0b9e06638faf6bfee333ba0a633f6fb6e4e6a)), closes [PKCS#12](https://github.com/PKCS/issues/12) [#14](https://github.com/camunda/d8ctl/issues/14)

## [0.6.1](https://github.com/camunda/d8ctl/compare/v0.6.0...v0.6.1) (2026-11-19)


### Bug Fixes

* build and run on Windows ([#14](https://github.com/camunda/d8ctl/issues/14)) ([#15](https://github.com/camunda/d8ctl/issues/15)) ([ef114ce](https://github.com/camunda/d8ctl/commit/ef114cebd8f17471a029dd5cfd4bb8bdab075a66)), closes [camunda/orchestration-cluster-api-dlang#27](https://github.com/camunda/orchestration-cluster-api-dlang/issues/27)

# [0.6.0](https://github.com/camunda/d8ctl/compare/v0.5.0...v0.6.0) (2026-11-15)


### Features

* runtime extensions — namespaces generated from a server's OpenAPI spec ([#13](https://github.com/camunda/d8ctl/issues/13)) ([ee39b0c](https://github.com/camunda/d8ctl/commit/ee39b0cc870d9012c4b197af4a4586d687204605)), closes [nano-ide#617](https://github.com/nano-ide/issues/617) [#9](https://github.com/camunda/d8ctl/issues/9)

# [0.5.0](https://github.com/camunda/d8ctl/compare/v0.4.0...v0.5.0) (2026-11-15)


### Features

* port the catalog generator to D as a reusable spec model ([#12](https://github.com/camunda/d8ctl/issues/12)) ([bd7b195](https://github.com/camunda/d8ctl/commit/bd7b1950ebb0687c84be243efde0ba7fae041d6c)), closes [#8](https://github.com/camunda/d8ctl/issues/8)

# [0.4.0](https://github.com/camunda/d8ctl/compare/v0.3.0...v0.4.0) (2026-11-14)


### Features

* custom HTTP headers (--header, CAMUNDA_DEFAULT_HEADERS) ([#10](https://github.com/camunda/d8ctl/issues/10)) ([edb9fcb](https://github.com/camunda/d8ctl/commit/edb9fcbbcc10ff84ed15a99f11629840a3568b58)), closes [#7](https://github.com/camunda/d8ctl/issues/7)

# [0.3.0](https://github.com/camunda/d8ctl/compare/v0.2.0...v0.3.0) (2026-11-14)


### Features

* read c8ctl profiles and Camunda Modeler connections ([7ddfba2](https://github.com/camunda/d8ctl/commit/7ddfba26f29e9346fb842ee6b00cd3ef8c8d95b3))

# [0.2.0](https://github.com/camunda/d8ctl/compare/v0.1.1...v0.2.0) (2026-11-14)


### Features

* connection profiles and --camunda-* config switches ([012c7f8](https://github.com/camunda/d8ctl/commit/012c7f8b36ee2e84d51e5214754291b66ec5798d))

## [0.1.1](https://github.com/camunda/d8ctl/compare/v0.1.0...v0.1.1) (2026-11-13)


### Bug Fixes

* send cluster-admin commands to the bare root server, not /v2 ([ad2a84f](https://github.com/camunda/d8ctl/commit/ad2a84f836bb508b1d54df29336369d777cfce74)), closes [camunda/orchestration-cluster-api-dlang#6](https://github.com/camunda/orchestration-cluster-api-dlang/issues/6)

# 0.1.0 (2026-11-13)

First pre-release. (Briefly published as v1.0.0 / v1.1.0; those were withdrawn.)


### Bug Fixes

* check the D SDK out inside the workspace in CI ([2064da1](https://github.com/camunda/d8ctl/commit/2064da12c618af239867c5aede2ef7ea96ce9698))
* put the whole OC surface under cluster ([ddd6a76](https://github.com/camunda/d8ctl/commit/ddd6a76e2346e6bf67aca5f8bf3731594a6871fd))


### Features

* source the spec from camunda/camunda via camunda-schema-bundler ([4c91e1c](https://github.com/camunda/d8ctl/commit/4c91e1c3de5b2a20144ac91fccb6448bd268e01c)), closes [#6](https://github.com/camunda/d8ctl/issues/6)
* expose top-level JSON body fields as --flags ([c99e07c](https://github.com/camunda/d8ctl/commit/c99e07c583b1997d87c8fb5eef52ec847ac8b7e9)), closes [orchestration-cluster-api-dlang#2](https://github.com/orchestration-cluster-api-dlang/issues/2)
* generate the OC command surface from the D SDK ([d4ce9b0](https://github.com/camunda/d8ctl/commit/d4ce9b053e14ad58af79464e5c50c1b598e56d52))
* GitHub Releases via semantic-release ([2e18200](https://github.com/camunda/d8ctl/commit/2e18200565f6d5b3c76c46a84a155e72a94841e5))
