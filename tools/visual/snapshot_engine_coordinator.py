"""Publish snapshot results without replacing an existing destination."""

import ctypes
import os

RENAME_EXCL = 0x00000004


def exclusive_rename(parent, source, target):
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    result = rename(parent, os.fsencode(source), parent, os.fsencode(target), RENAME_EXCL)
    if result != 0:
        reason = ctypes.get_errno()
        raise OSError(reason, os.strerror(reason), target)
