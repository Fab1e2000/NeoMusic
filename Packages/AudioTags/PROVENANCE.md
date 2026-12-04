# AudioTags

Source: https://github.com/sbooth/CXXTagLib
Version: CXXTagLib 2.3.2 (revision 9e499ea0a69d107791ac0a2fe9d6a59cf401c6f9), packaging TagLib 2.3.2 for SwiftPM.

The bridge uses the package's MP3 and FLAC implementations. TagLib is distributed
under the LGPL-2.1 / MPL dual license; see `COPYING.LGPL` and `COPYING.MPL`.
The bundled utfcpp code uses the Boost Software License 1.0 (see `UTFCPP-LICENSE`).

The package manifest (`Package.swift`) and MP3/FLAC bridge
(`Sources/AudioTagBridge/AudioTagBridge.mm`) are NeoMusic code. The bridge's tag and
cover operations are adapted from NeoDizzy (GPL-3.0), limited to download
finalization. It does not decode or re-encode audio.
