#!/usr/bin/env python3
"""Upload the store screenshots and app preview that tools/store_media.sh made to the App Store version being prepared (en-US), replacing what is there,
and the listing text in store/metadata.md (subtitle, promotional text, keywords, description).

  ASC_KEY_ID=... ASC_ISSUER_ID=... python3 tools/store_upload.py <folder> [--text-only]
"""
import glob, hashlib, os, re, sys, time, urllib.request
sys.path.insert(0, os.path.dirname(__file__))
from asc_api import api  # noqa: E402

BUNDLE = "dev.optoutkit.app"
SHOT_TYPE, PREVIEW_TYPE = "APP_IPHONE_67", "IPHONE_67"  # the 6.9-inch display (1320 x 2868; previews 886 x 1920)


def listing():
    s = open(os.path.join(os.path.dirname(__file__), "..", "store", "metadata.md")).read()
    part = lambda name, end: s.split(f"**{name}**\n", 1)[1].split(end, 1)[0].strip()
    return {"promotionalText": part("Promotional text", "\n**"), "keywords": part("Keywords", "\n**"), "description": part("Description", "\n**What's new")}


def upload(kind, parent_rel, parent_id, path, extra=None):
    data = open(path, "rb").read()
    body = {"data": {"type": kind, "attributes": {"fileName": os.path.basename(path), "fileSize": len(data), **(extra or {})},
                     "relationships": {parent_rel: {"data": {"type": parent_rel + "s", "id": parent_id}}}}}
    made = api("POST", f"/v1/{kind}", body)["data"]
    for op in made["attributes"]["uploadOperations"]:
        chunk = data[op["offset"]:op["offset"] + op["length"]]
        req = urllib.request.Request(op["url"], data=chunk, method=op["method"])          # Apple's upload URL: no token
        for h in op["requestHeaders"]:
            req.add_header(h["name"], h["value"])
        urllib.request.urlopen(req, timeout=300).read()
    api("PATCH", f"/v1/{kind}/{made['id']}", {"data": {"type": kind, "id": made["id"],
                                                        "attributes": {"uploaded": True, "sourceFileChecksum": hashlib.md5(data).hexdigest()}}})
    return made["id"]


def the_set(loc, kind, attr, value):
    sets = api("GET", f"/v1/appStoreVersionLocalizations/{loc}/{kind}s")["data"]
    found = next((x for x in sets if x["attributes"][attr] == value), None)
    if found:
        return found["id"]
    return api("POST", f"/v1/{kind}s", {"data": {"type": kind + "s", "attributes": {attr: value},
                                                 "relationships": {"appStoreVersionLocalization": {"data": {"type": "appStoreVersionLocalizations", "id": loc}}}}})["data"]["id"]


def main():
    folder = sys.argv[1]
    app = api("GET", f"/v1/apps?filter[bundleId]={BUNDLE}")["data"][0]["id"]
    version = next(v for v in api("GET", f"/v1/apps/{app}/appStoreVersions")["data"] if v["attributes"]["appStoreState"] in ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED"))
    loc = next(x for x in api("GET", f"/v1/appStoreVersions/{version['id']}/appStoreVersionLocalizations")["data"] if x["attributes"]["locale"] == "en-US")["id"]
    text = listing()
    assert len(text["description"]) <= 4000 and len(text["keywords"]) <= 100 and len(text["promotionalText"]) <= 170
    api("PATCH", f"/v1/appStoreVersionLocalizations/{loc}", {"data": {"type": "appStoreVersionLocalizations", "id": loc, "attributes": text}})
    print("listing text updated", {k: len(v) for k, v in text.items()})
    subtitle = open(os.path.join(os.path.dirname(__file__), "..", "store", "metadata.md")).read().split("- **Subtitle:** ", 1)[1].split("\n", 1)[0].strip()
    assert len(subtitle) <= 30
    info = next(i for i in api("GET", f"/v1/apps/{app}/appInfos")["data"] if i["attributes"]["state"] != "READY_FOR_DISTRIBUTION")
    iloc = next(x for x in api("GET", f"/v1/appInfos/{info['id']}/appInfoLocalizations")["data"] if x["attributes"]["locale"] == "en-US")["id"]
    api("PATCH", f"/v1/appInfoLocalizations/{iloc}", {"data": {"type": "appInfoLocalizations", "id": iloc, "attributes": {"subtitle": subtitle}}})
    print("subtitle", subtitle)
    if "--text-only" in sys.argv:
        return
    shots = sorted(glob.glob(os.path.join(folder, "[1-9]-*.png")), key=lambda p: int(re.match(r"(\d+)", os.path.basename(p)).group(1)))
    sset = the_set(loc, "appScreenshotSet", "screenshotDisplayType", SHOT_TYPE)
    # The new ones go up before the old ones are deleted, so a failure part way never leaves the listing without screenshots (2026-12-07). A set holds 10,
    # so the old ones are deleted first only when both would not fit.
    old = [x["id"] for x in api("GET", f"/v1/appScreenshotSets/{sset}/appScreenshots")["data"]]
    if len(old) + len(shots) > 10:
        for i in old:
            api("DELETE", f"/v1/appScreenshots/{i}")
        old = []
    ids = [upload("appScreenshots", "appScreenshotSet", sset, p) for p in shots]
    for i in old:
        api("DELETE", f"/v1/appScreenshots/{i}")
    api("PATCH", f"/v1/appScreenshotSets/{sset}/relationships/appScreenshots", {"data": [{"type": "appScreenshots", "id": i} for i in ids]})
    print("screenshots", [os.path.basename(p) for p in shots])
    preview = os.path.join(folder, "preview.mp4")
    if os.path.exists(preview):
        pset = the_set(loc, "appPreviewSet", "previewType", PREVIEW_TYPE)
        for old in api("GET", f"/v1/appPreviewSets/{pset}/appPreviews")["data"]:
            api("DELETE", f"/v1/appPreviews/{old['id']}")
        pid = upload("appPreviews", "appPreviewSet", pset, preview, {"mimeType": "video/mp4"})
        print("preview uploaded", pid)
    # Apple processes each file; report what it says.
    for _ in range(30):
        states = [x["attributes"]["assetDeliveryState"]["state"] for x in api("GET", f"/v1/appScreenshotSets/{sset}/appScreenshots")["data"]]
        if all(s in ("COMPLETE", "FAILED") for s in states):
            break
        time.sleep(5)
    print("screenshot states", states)


if __name__ == "__main__":
    main()
