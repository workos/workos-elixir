# Changelog

## [4.1.0](https://github.com/workos/workos-elixir/compare/v4.0.1...v4.1.0) (2026-12-19)


### Features

* **directory_sync:** Add directory sync API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **events:** Add enum `IssuerTrustType` ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **multi_factor_auth:** Add MFA API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **organizations:** Add organization API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **pipes:** Add Pipes API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **sso:** Add SSO API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **user_management:** Update user management API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **webhooks:** Add webhook API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))


### Bug Fixes

* **events:** Update events API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **organizations:** Update organization API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **pipes:** Update Pipes API surface ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **user_management:** Update user management documentation ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))
* **vault:** Update vault documentation ([#142](https://github.com/workos/workos-elixir/issues/142)) ([97521b5](https://github.com/workos/workos-elixir/commit/97521b58c43f7d843225fb83699c7dcd95c2d28c))

## [4.0.1](https://github.com/workos/workos-elixir/compare/v4.0.0...v4.0.1) (2026-12-16)


### Bug Fixes

* **generated:** Rename the struct fields `after_` and `use_` to `after` and `use` ([#139](https://github.com/workos/workos-elixir/issues/139)) ([1e9adc0](https://github.com/workos/workos-elixir/commit/1e9adc0d68ad5534b73b0585cee6fda4b18d12ba))

## [4.0.0](https://github.com/workos/workos-elixir/compare/v3.1.0...v4.0.0) (2026-12-09)

### ⚠ BREAKING CHANGES

* The [v4 migration guide](https://github.com/workos/workos-elixir/blob/main/docs/V4_MIGRATION_GUIDE.md) shows how to update your code for each breaking change in 4.0.0. No function and no struct field has a new name. The compiler gives a warning, and not an error, for most of the changes, and it gives no message for some of them. To upgrade, run `mix compile --force --warnings-as-errors`, and then do the steps in the guide. ([#138](https://github.com/workos/workos-elixir/issues/138))
* **generated:** This release removes `WorkOS.PipesProvider`, and `WorkOS.Pipes` now has its two functions. `WorkOS.UserManagement.send_verification_email` and `WorkOS.Pipes.list_organization_data_integration_configurations` have a new `params` argument before `opts`, and the compiler gives no warning for an old call. `WorkOS.DataIntegrationCredentialsResponseCredential` is now `WorkOS.DataIntegrationVendedCredential`, and its `auth_method` field is an atom. Eight enum modules, for example `WorkOS.ConnectionType`, do not have the value `:discord_oauth`. ([#130](https://github.com/workos/workos-elixir/issues/130))
* **session:** `WorkOS.Session.authenticate/1` now verifies the signature of the access token when the session has a client. The client must have a `client_id`, and the function raises if the JWKS request fails. A token that does not verify gives the reason `"invalid_jwt"`. `WorkOS.Session.authenticate/2` is deprecated. ([#128](https://github.com/workos/workos-elixir/issues/128))

### Features

* **generated:** Regenerate the SDK from the OpenAPI spec ([#130](https://github.com/workos/workos-elixir/issues/130)) ([70cc28a](https://github.com/workos/workos-elixir/commit/70cc28ad2a58741a424c67dff5e6e6bf3627a88a))
* **session:** accept each JWT algorithm that the JWKS key can verify ([#128](https://github.com/workos/workos-elixir/issues/128)) ([257ce8b](https://github.com/workos/workos-elixir/commit/257ce8b5ee446697bc2fa84d7933c0ff921ea421))
* **workload-identity:** Add workload identity federation ([#122](https://github.com/workos/workos-elixir/issues/122)) ([58a1e31](https://github.com/workos/workos-elixir/commit/58a1e31cf49248897ac4d6c584d1f8b3bdfa5aad))


### Bug Fixes

* **pagination:** defer fetching the next page until needed ([#125](https://github.com/workos/workos-elixir/issues/125)) ([a44b2e9](https://github.com/workos/workos-elixir/commit/a44b2e934d22aba6926cf82ce0a77a8b17c9c041))
* **session:** reject an access token that has no exp claim ([#127](https://github.com/workos/workos-elixir/issues/127)) ([c0f7086](https://github.com/workos/workos-elixir/commit/c0f7086d7a1bd8ee9eb22b197f37ec84405af9f9))
* **session:** Verify access token signatures when authenticating with a client ([#120](https://github.com/workos/workos-elixir/issues/120)) ([7956969](https://github.com/workos/workos-elixir/commit/795696973c4ec5372e15c5ca15ad739a359ac30d))


### Documentation

* Add the v4 migration guide ([#138](https://github.com/workos/workos-elixir/issues/138)) ([0906bc7](https://github.com/workos/workos-elixir/commit/0906bc78085487c59e0f8b01d1548885cbb3dd9b))

* [#136](https://github.com/workos/workos-elixir/pull/136) feat(generated)!: regenerate from spec (4 changes)

  **Features**
  * **[organizations](https://workos.com/docs/reference/organization)**:
    * Added `deprecated_events` to `ErrorBodyCode`
  * **[webhooks](https://workos.com/docs/reference/webhooks)**:
    * Added model `DeprecatedEventsErrorBody`

  **Fixes**
  * **[webhooks](https://workos.com/docs/reference/webhooks)**:
    * Changed errors for endpoint `POST /webhook_endpoints`
    * Changed errors for endpoint `PATCH /webhook_endpoints/{id}`

## [3.1.0](https://github.com/workos/workos-elixir/compare/v3.0.1...v3.1.0) (2026-08-13)


### Features

* expose authentication method on action contexts ([#117](https://github.com/workos/workos-elixir/issues/117)) ([62c075b](https://github.com/workos/workos-elixir/commit/62c075bda16248dadc5c2249b7e226d962f4a2ee))


### Bug Fixes

* parse AuthKit Actions request into flat ActionContext ([#115](https://github.com/workos/workos-elixir/issues/115)) ([bd0a7a0](https://github.com/workos/workos-elixir/commit/bd0a7a06d1f0cc31a60e7fbf353f2941e397b1ae))

## [3.0.1](https://github.com/workos/workos-elixir/compare/v3.0.0...v3.0.1) (2026-08-05)


### Bug Fixes

* Cast paginated list items to their element type ([#113](https://github.com/workos/workos-elixir/issues/113)) ([44d886b](https://github.com/workos/workos-elixir/commit/44d886b1c65cb78efe8f428b8b2e8401ac7660f2))

## [3.0.0](https://github.com/workos/workos-elixir/compare/v2.0.0...v3.0.0) (2026-07-29)


### ⚠ BREAKING CHANGES

* Regenerate SDK from the OpenAPI spec via oagen ([#111](https://github.com/workos/workos-elixir/issues/111))

### Features

* Add custom_attributes field to OrganizationMembership ([#82](https://github.com/workos/workos-elixir/issues/82)) ([3af9d66](https://github.com/workos/workos-elixir/commit/3af9d66649ec542d933b3304f7f3b3e43d416edb))
* Regenerate SDK from the OpenAPI spec via oagen ([#111](https://github.com/workos/workos-elixir/issues/111)) ([f99dc9a](https://github.com/workos/workos-elixir/commit/f99dc9a30dbb4d71f5af8ef01ff9bd1082105a6a))

## [2.0.0](https://github.com/workos/workos-elixir/compare/v1.2.3...v2.0.0) (2026-07-02)


### Features

* raise Elixir floor to 1.16, OTP to 26, and test through 1.20 ([#105](https://github.com/workos/workos-elixir/issues/105)) ([bf5965a](https://github.com/workos/workos-elixir/commit/bf5965a704cbedf9b79adcccddaafee3b8649d65))


### Bug Fixes

* **deps:** make hackney an optional dependency (additionally: bump hackney to 4.x to address security advisories) ([#104](https://github.com/workos/workos-elixir/issues/104)) ([1ba9809](https://github.com/workos/workos-elixir/commit/1ba98096b19a43ef81ad64cd1be886ea971e706c))
* **renovate:** explicitly enable minor and patch updates ([#102](https://github.com/workos/workos-elixir/issues/102)) ([d781f4e](https://github.com/workos/workos-elixir/commit/d781f4ed888dde4c1fbd62b827a4ba41e6230c83))


### Miscellaneous Chores

* release 2.0.0 ([fbe5139](https://github.com/workos/workos-elixir/commit/fbe5139697a60648dd1f106249be73935824236e))

## [1.2.3](https://github.com/workos/workos-elixir/compare/v1.2.2...v1.2.3) (2026-05-13)


### Bug Fixes

* include custom_attributes on SSO Profile struct ([#100](https://github.com/workos/workos-elixir/issues/100)) ([9806424](https://github.com/workos/workos-elixir/commit/9806424c2d88e64bdaa5e0d5c9ab51cdc304aa13))

## [1.2.2](https://github.com/workos/workos-elixir/compare/v1.2.1...v1.2.2) (2026-05-02)


### Bug Fixes

* set canonical User-Agent header format ([#99](https://github.com/workos/workos-elixir/issues/99)) ([460a2fb](https://github.com/workos/workos-elixir/commit/460a2fb64f15558d2087139859b2a50ed71cefd8))
* update renovate rules ([#94](https://github.com/workos/workos-elixir/issues/94)) ([336847e](https://github.com/workos/workos-elixir/commit/336847e69dc5703eb903fa0178f2776808479e0e))

## [1.2.1](https://github.com/workos/workos-elixir/compare/v1.2.0...v1.2.1) (2026-02-11)


### Bug Fixes

* add external_id support to create/update operations for Organization ([#90](https://github.com/workos/workos-elixir/issues/90)) ([d616563](https://github.com/workos/workos-elixir/commit/d6165633ba26b65e0f64082c40f871da9a0079a6))

## [1.2.0](https://github.com/workos/workos-elixir/compare/v1.1.4...v1.2.0) (2026-02-09)


### Features

* Add external_id support for User and Organization entities ([#83](https://github.com/workos/workos-elixir/issues/83)) ([0394535](https://github.com/workos/workos-elixir/commit/0394535bb425b70c45c9e3cd852711395f0dead2))
* Add lint-pr-title workflow ([#88](https://github.com/workos/workos-elixir/issues/88)) ([4972e11](https://github.com/workos/workos-elixir/commit/4972e11fa0fbfc99c1ffa87eee9c12d014d3095d))
