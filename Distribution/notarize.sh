#!/bin/bash
#
# Notarize + staple a finished artifact so it opens without warnings on other Macs.
#
#   notarize.sh dist/Latensia-0.1.0-2.dmg
#
# Signing proves who built it; notarization is Apple's separate check that Gatekeeper wants on every
# other Mac. This submits the artifact, waits for the result, staples the ticket (so it also verifies
# offline) and asserts Gatekeeper accepts it.
#
# Credentials (from .envrc): NOTARY_PROFILE, a notarytool keychain profile (see .envrc-template).

source "$(dirname "$0")/common.sh"

ARTIFACT="${1:-}"
[[ -n "$ARTIFACT" ]] || die "usage: notarize.sh <artifact .dmg>"
[[ -e "$ARTIFACT" ]] || die "artifact not found: $ARTIFACT"
[[ -n "${NOTARY_PROFILE:-}" ]] || die "NOTARY_PROFILE is not set (see .envrc-template)"

log "submitting $(basename "$ARTIFACT") to the Apple notary service (can take a few minutes)"
xcrun notarytool submit "$ARTIFACT" --keychain-profile "$NOTARY_PROFILE" --wait

log "stapling the ticket"
xcrun stapler staple "$ARTIFACT"

log "verifying"
xcrun stapler validate "$ARTIFACT"
spctl --assess --type open --context context:primary-signature -vv "$ARTIFACT"

log "notarized + stapled $ARTIFACT"
