import plistlib

import pytest

from ota import entitlements as ents, manifest

TEAM = "45N44SDC38"


def apple_adhoc_profile_ents(bundle_id, extra):
    """Shape of an Apple Ad Hoc profile's Entitlements for this team (as in the real dev profile)."""
    return {"application-identifier": f"{TEAM}.{bundle_id}", "com.apple.developer.team-identifier": TEAM,
            "get-task-allow": False, "keychain-access-groups": [f"{TEAM}.*", "com.apple.token"], **extra}


@pytest.fixture
def declared(settings):
    return {b["bundle_id"]: b["declared_entitlements"] for b in settings.app_config["bundles"]}


def test_app_config_matches_project(settings):
    ids = {b["bundle_id"]: b["kind"] for b in settings.app_config["bundles"]}
    assert ids == {"com.koda.ios.t45n44": "app", "com.koda.ios.t45n44.widget": "appex",
                   "com.koda.ios.t45n44.share": "appex"}
    assert settings.app_config["team_id"] == TEAM


def test_main_app_entitlements(declared):
    bid = "com.koda.ios.t45n44"
    pe = apple_adhoc_profile_ents(bid, {"com.apple.developer.carplay-audio": True, "com.apple.developer.siri": True,
                                        "com.apple.security.application-groups": ["group.com.koda.ios.t45n44"],
                                        "com.apple.developer.associated-domains": "*"})
    out, warnings = ents.derive(pe, declared[bid], TEAM, bid)
    # identical to what Xcode signs the app with, except get-task-allow=false
    assert out == {"application-identifier": f"{TEAM}.{bid}", "com.apple.developer.team-identifier": TEAM,
                   "get-task-allow": False, "com.apple.developer.carplay-audio": True,
                   "com.apple.developer.siri": True,
                   "com.apple.security.application-groups": ["group.com.koda.ios.t45n44"]}
    assert warnings == []  # keychain groups / associated domains are granted but not declared -> not added


@pytest.mark.parametrize("bid", ["com.koda.ios.t45n44.widget", "com.koda.ios.t45n44.share"])
def test_extension_entitlements(declared, bid):
    pe = apple_adhoc_profile_ents(bid, {"com.apple.security.application-groups": ["group.com.koda.ios.t45n44"]})
    out, warnings = ents.derive(pe, declared[bid], TEAM, bid)
    assert out == {"application-identifier": f"{TEAM}.{bid}", "com.apple.developer.team-identifier": TEAM,
                   "get-task-allow": False, "com.apple.security.application-groups": ["group.com.koda.ios.t45n44"]}
    assert not warnings


def test_capability_missing_from_profile_is_dropped_with_warning(declared):
    bid = "com.koda.ios.t45n44"
    pe = apple_adhoc_profile_ents(bid, {"com.apple.security.application-groups": ["group.other"]})
    out, warnings = ents.derive(pe, declared[bid], TEAM, bid)
    assert "com.apple.developer.siri" not in out and "com.apple.developer.carplay-audio" not in out
    assert "com.apple.security.application-groups" not in out
    assert len(warnings) == 3


def test_wildcards_and_profile_valued_keys():
    bid = "com.x"
    pe = apple_adhoc_profile_ents(bid, {"aps-environment": "production"})
    out, _ = ents.derive(pe, {"keychain-access-groups": [f"{TEAM}.com.x", "OTHER.y"], "aps-environment": "development",
                              "get-task-allow": True}, TEAM, bid)
    assert out["keychain-access-groups"] == [f"{TEAM}.com.x"]
    assert out["aps-environment"] == "production"
    assert out["get-task-allow"] is False


def test_wrong_profile_rejected(declared):
    with pytest.raises(ValueError):
        ents.derive(apple_adhoc_profile_ents("com.other", {}), {}, TEAM, "com.koda.ios.t45n44")


def test_manifest_plist():
    body = manifest.build("https://h/b/1/A.ipa", "com.koda.ios.t45n44", "5.4", "A!", "https://h/i57.png",
                          "https://h/i512.png")
    item = plistlib.loads(body)["items"][0]
    assert item["metadata"] == {"bundle-identifier": "com.koda.ios.t45n44", "bundle-version": "5.4",
                                "kind": "software", "title": "A!"}
    kinds = {a["kind"]: a["url"] for a in item["assets"]}
    assert kinds == {"software-package": "https://h/b/1/A.ipa", "display-image": "https://h/i57.png",
                     "full-size-image": "https://h/i512.png"}
    assert manifest.itms_url("https://h/b/1/manifest.plist") == \
        "itms-services://?action=download-manifest&url=https%3A%2F%2Fh%2Fb%2F1%2Fmanifest.plist"
