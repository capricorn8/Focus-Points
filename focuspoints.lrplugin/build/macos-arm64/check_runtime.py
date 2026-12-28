# Execute only during the extracted acceptance check.
import os
if os.environ.get("FOCUSMASK_CHECK_OPENSSL"):
    import ctypes, _ssl, _hashlib, ssl, sys
    from pathlib import Path
    root = Path(sys._MEIPASS).resolve()
    expected = os.environ["FOCUSMASK_CHECK_OPENSSL"]
    assert ssl.OPENSSL_VERSION.split()[1] == expected
    assert ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT).get_ciphers()
    assert _hashlib.new("sha256", b"abc").hexdigest() == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    dyld = ctypes.CDLL(None)
    image = dyld._dyld_get_image_name
    image.restype = ctypes.c_char_p
    paths = [Path(os.fsdecode(image(i))).resolve() for i in range(dyld._dyld_image_count())]
    for stem in ("libssl", "libcrypto"):
        loaded = [p for p in paths if p.name.startswith(stem)]
        assert loaded == [root / (stem + ".3.dylib")], loaded
        print(loaded, ssl.OPENSSL_VERSION)
    for module in (_ssl, _hashlib):
        assert Path(module.__file__).resolve().is_relative_to(root)
