# Pin npm packages by running ./bin/importmap

pin "application"
pin "@hotwired/turbo-rails", to: "turbo.min.js"
pin "@hotwired/stimulus", to: "stimulus.min.js"
pin "@hotwired/stimulus-loading", to: "stimulus-loading.js"
# libsodium.js 0.8.4, sumo build (Argon2), copied unmodified from the ES
# modules in the npm packages (tarballs checked against the registry's
# integrity hashes). Update them by hand, not with bin/importmap, which
# would fetch CDN bundles instead.
#   libsodium-wrappers-sumo.js  libsodium-wrappers-sumo@0.8.4 dist/modules-sumo-esm/libsodium-wrappers.mjs
#                               sha256 40de1ef7cb8f2caae02c2a8f04809151904fa28cb9364cadedc57af89a6c9284
#   libsodium-sumo.js           libsodium-sumo@0.8.4 dist/modules-sumo-esm/libsodium-sumo.mjs
#                               sha256 4c94708f7e78eac7a32b29e2ce0ff96f4bd599d78c129f27bf8a061e20776c8c
pin "libsodium-wrappers-sumo", preload: true
pin "libsodium-sumo", preload: true
# Key derivation, envelopes and message encryption, imported by the invite,
# message form and delivery pages.
pin "lastsignal/crypto", to: "lastsignal/crypto.js"
pin_all_from "app/javascript/controllers", under: "controllers"
