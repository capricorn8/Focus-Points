"""Acceptance only. Also usable against an existing onedir with python -I -S."""
import os
import sys


def verify_openssl(root, expected):
    import ctypes as ct
    import _ssl, _hashlib, ssl
    from pathlib import Path

    def require(ok, detail):
        if not ok:
            raise RuntimeError(str(detail))

    root = Path(root).resolve(strict=True)
    require(ssl.OPENSSL_VERSION.split()[1] == expected, ssl.OPENSSL_VERSION)
    require(ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT).get_ciphers(), "No TLS ciphers")
    require(_hashlib.new("sha256", b"abc").hexdigest() ==
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA256 mismatch")
    for module in (_ssl, _hashlib):
        require(Path(module.__file__).resolve(strict=True).is_relative_to(root), module.__file__)

    dyld = ct.CDLL(None)
    image = dyld._dyld_get_image_name
    image.argtypes = [ct.c_uint32]
    image.restype = ct.c_char_p
    paths = {Path(os.fsdecode(image(i))).resolve() for i in range(dyld._dyld_image_count())}
    crypto, tls = (root / name for name in ("libcrypto.3.dylib", "libssl.3.dylib"))
    for path in (crypto, tls):
        require(path in paths and path.resolve(strict=True) == path, ("missing bundled image", path))
    for p in paths:
        if p.name.startswith(("libcrypto", "libssl")) and p not in (crypto, tls):
            require(p.is_relative_to("/usr/lib") or p.is_relative_to("/System/Library"),
                    ("unexpected third-party SSL image", p))

    # Look up imports in each already-loaded consumer's dependency scope.
    # No global symbol lookup or fallback that could load a missing library.
    class Info(ct.Structure):
        _fields_ = [("fname", ct.c_char_p), ("base", ct.c_void_p),
                    ("symbol", ct.c_char_p), ("address", ct.c_void_p)]

    dyld.dladdr.argtypes = [ct.c_void_p, ct.POINTER(Info)]
    dyld.dladdr.restype = ct.c_int
    for consumer, symbol, provider in (
        (_ssl.__file__, "SSL_CTX_new", tls),
        (_ssl.__file__, "OpenSSL_version", crypto),
        (_hashlib.__file__, "EVP_DigestInit_ex", crypto),
        (tls, "EVP_MD_fetch", crypto),
    ):
        handle = ct.CDLL(os.fspath(consumer), mode=getattr(os, "RTLD_NOLOAD", 0x10) | os.RTLD_LOCAL)
        info = Info()
        require(dyld.dladdr(ct.cast(getattr(handle, symbol), ct.c_void_p), ct.byref(info)),
                (consumer, symbol))
        actual = Path(os.fsdecode(info.fname)).resolve(strict=True)
        require(actual == provider, (consumer, symbol, actual, provider))
        print(consumer, symbol, actual, ssl.OPENSSL_VERSION)


if os.environ.get("FOCUSMASK_CHECK_OPENSSL"):
    if getattr(sys, "frozen", False):
        bundle_root = sys._MEIPASS
    else:
        if not (sys.flags.isolated and sys.flags.no_site and sys.version_info[:3] == (3, 12, 10)):
            raise RuntimeError("Archive check requires CPython 3.12.10 -I -S")
        bundle_root = os.path.abspath(sys.argv[1])
        sys.path.insert(0, os.path.join(bundle_root, "python3.12", "lib-dynload"))
    verify_openssl(bundle_root, os.environ["FOCUSMASK_CHECK_OPENSSL"])
