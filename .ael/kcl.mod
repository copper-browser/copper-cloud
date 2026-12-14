[package]
name = "copper_cloud"
edition = "v0.13.3"
version = "0.1.0"

[dependencies]
ael = { path = ".gen/ael" }
packs = { path = ".gen/packs" }

[ael]
packs = ["security"]
ignore = ["portal/eslint.config.mjs", "crates/*/tests/**"]
