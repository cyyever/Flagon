License bundle maintenance
==========================

Flagon/cmake/CollectLicenses.py copies the original project and component license
files and notices into the app's Contents/Resources/Licenses. It also collects
copyright/license comment blocks from upstream source headers to retain notices
that are not repeated in a top-level license file. The collection includes some
optional upstream code; file-specific terms remain authoritative.

Steam's native Microsoft D3DCompiler DLLs are external binaries. Their separate
provenance notice and pinned package/DLL hashes are retained under D3DCompiler/
in the app. They are not represented as GPL source or covered by Flagon's license.

Git component notices come directly from the checked-out sources. Downloaded
dependency notices are byte-for-byte snapshots under third-party/, extracted from
the SHA-256-pinned source archives identified by third-party/SOURCES.json. This
lets assembly retain notices even after build caches or extracted source trees
are removed. The collector rejects snapshots whose version or archive digest no
longer matches cmake/Dependencies.cmake, or whose saved file bytes have changed.

After updating a downloaded dependency, refresh its notices from the new archive:

  python3 Flagon/cmake/CollectLicenses.py --refresh-downloads

The command reads build/downloads, verifies the archive hashes against the build
definitions, and writes the snapshots and provenance file. Review that diff with
the dependency update. It does not download files or alter runtime binaries.

SourceVersions.json and SOURCE-CODE.txt are generated from the current checkout
when the app is built. They identify sources and build definitions, but are not a
complete Corresponding Source archive. This collection is not a claim that every
file's licensing or every distribution obligation has received a legal audit.
