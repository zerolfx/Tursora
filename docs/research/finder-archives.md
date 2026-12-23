# Compress and extract, compared with Finder (2026-09-12)

On a real machine: macOS 26.3 (25D125). The scope is ordinary ZIP compression and extraction; passwords, Apple Archive, CPIO and split archives are not part of this implementation.

## Evidence from Finder's own resources on this machine

Extraction commands:

```sh
strings /System/Library/CoreServices/Finder.app/Contents/Resources/Base.lproj/MenuBar.nib
plutil -convert json -o - /System/Library/CoreServices/Finder.app/Contents/Resources/en.lproj/LocalizableMerged.strings
plutil -convert json -o - /System/Library/CoreServices/Finder.app/Contents/Resources/en.lproj/Localizable.strings
```

`MenuBar.nib` has `Compress` → `cmdArchive:`; there is also a separate password-protected compression command, which is not implemented here.

`LocalizableMerged.strings`:

| Key | English value |
| --- | --- |
| `N168_V1` | `Compress` |
| `N168_V2` | `Compress “^1”` |
| `N168_V3` | `Compress ^0 Items` |
| `AR40` | `Archive` |
| `CO2` | `Zip archive` |
| `CO3` | `Apple Archive` |
| `CO4` | `CPIO archive` |
| `CO5` | `CPGZ archive` |

Apple's [guide to compressing and uncompressing](https://support.apple.com/en-ie/guide/mac-help/mchlp2528/mac) describes right-click compression, `.zip` appended to a single item's name, `Archive.zip` for several items, and double-clicking a ZIP to uncompress it. Tursora's explicit `Extract` menu exists to make the operation discoverable inside the app; no corresponding menu wording was extracted from the Finder resources above, so it is not claimed to be a Finder menu of the same name.

## Evidence from the system tools, and implementation limits

The examples in `man ditto` on this machine explicitly use `-c -k --sequesterRsrc --keepParent` to match Finder's compression. Tursora first copies the selected items into an exclusive working directory and then runs `-c -k --rsrc --sequesterRsrc` on the contents of that working directory, so the root of the ZIP contains the selected items directly, with no extra layer of temporary directory around them.

`/usr/bin/tar --version` on this machine: `bsdtar 3.5.3 - libarchive 3.7.4`. The `SECURITY` and `-P` sections of `man bsdtar` state that by default it strips the leading slash from absolute paths, rejects entries containing `..`, and refuses to write into another directory through an intermediate symbolic link. The implementation does not use `-P` or `-U`, which would turn those protections off. The extraction root is always brand new; on failure the whole working tree is discarded and no partial result is merged into a user directory.

`--no-same-owner`, `--no-same-permissions` and `--no-fflags` restrict the restoration of ownership and permissions; `--mac-metadata` preserves the AppleDouble resource fork in a ZIP. `--no-acls` does not cover the access control list in the same AppleDouble data: measured on 2026-12-23, `--mac-metadata` restores it all the same (see below). A comparison on a real machine confirmed that passing `--xattrs` alone does not restore the resource fork — `--mac-metadata` is required. A round trip has been verified with a file that carries both a resource fork and the execute permission. The quarantine on a downloaded ZIP is also propagated to the extracted products, and walking the tree and setting attributes do not follow symbolic links. An item the ZIP stores read-only is made writable for the attribute and then gets its mode back; a folder stored without read or search permission is opened the same way for as long as its contents are visited.

Standard input set to `/dev/null` is **not enough** to prevent a password prompt: the tool may open `/dev/tty`. [libarchive's `tar/read.c`](https://raw.githubusercontent.com/libarchive/libarchive/master/tar/read.c) does not install the interactive callback when `--passphrase` is supplied. The implementation passes a random value so that an encrypted archive fails without a prompt; there is no password entry and no password storage.

The result is published only after the tool finishes successfully. A single root item lands directly in the target directory; several root items go into a folder named after the archive. Collisions increment by the numeric-suffix rule used for existing items; `renamex_np(RENAME_EXCL)` provides both atomic publication and non-overwriting, including for concurrent requests and dangling symbolic links. A single root folder stored read-only is made writable for that rename, which the system otherwise refuses, and then gets its mode back. This publication / collision policy is a deliberate Tursora choice; Finder boundaries that have not been measured case by case are not treated as evidence.

## Archived access control lists and closed folders (2026-12-23)

`ditto` writes an item's access control list into its AppleDouble data and `bsdtar --mac-metadata` puts it back, so a ZIP of Documents, which macOS protects with `group:everyone deny delete`, unpacked in full and was then refused on publication with `EACCES`. The flags `ditto` marks as inherited come back marked as inherited, so they do not tell an archived entry from one the destination folder hands down. Extract therefore replaces every list with the one a new folder or file gets in the working directory, read from a probe of each kind that is made only where the folder has a list at all. A new symbolic link gets none, and none is given to an extracted one.

- `deny delete_child` on a staged folder refuses moving its children out, so the scaffolding folders of a browsed selection lose their list too.
- `acl_set_link_np` returns `ENOTSUP` for a symbolic link. Its own list can be set through a descriptor opened with `O_SYMLINK`. Without that, a link carrying a list could be neither copied nor compressed, and Compress left its hidden working folder behind. `copyfile` copies a link's list only when the copied link leads nowhere.
- A ZIP that records a folder at 0644, 0600, 0111 or 0000 extracted, but not once it carried `com.apple.quarantine`: the attribute walk could not enter the folder. In a browsed ZIP the package was published with only the value `bsdtar` itself writes on the members it could not reach.

Every case was reproduced with the unchanged code first, and `ArchiveSmokeTests` and `TransferSmokeTests` hold checks that fail without the fix. Not solved: on exFAT and FAT32 `bsdtar` itself fails with "Failed to restore metadata: Operation not supported" for a ZIP that carries such a list, and nothing can be extracted into a folder that hands "deny delete" down to new items, because the working directory made there is bound by it as well. The packaged app was not looked at.

## Automated verification

`ArchiveSmokeTests.run(completion:)` contributes 31 separate model checks to the main smoke suite: round trips for a single item/several items/a folder, spaces/Unicode/a leading hyphen, an existing file/directory/dangling link of the same name, concurrent publication, relative symbolic links, resource forks, the execute permission, quarantine, failures on a corrupt/encrypted/empty archive, escapes through a parent path and through a symbolic link, and cleanup after an error with the original files preserved. Every success and failure callback additionally asserts that it runs on the main thread. The UI path is covered by the main smoke suite.
