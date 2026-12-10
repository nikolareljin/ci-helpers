# distribute-amazon-appstore fixture

`make_apk.py` writes a minimal APK: a zip holding a binary
AndroidManifest.xml (Android binary XML, as aapt2 writes it) and a
classes.dex placeholder. The distribute-amazon-appstore.yml self-test packs
it, and `tests/amazon_appstore_verdicts.sh` builds its cases with it. It is
not a working app and is never submitted.
