# Development status — 1.4 / 10404

This branch contains the current development source, published on 15 December 2026. It is ahead of the notarized 1.4 / 10400 DMG on GitHub Releases. No application binary for build 10404 has been published.

The latest changes focus on quarantine, cancellation, restore and hosts-file handling. Cleanup checks the hosts backup and command-size limits before moving files, preserves hosts permissions and rechecks the content before replacing it. Restore keeps existing destination files, leaves unverifiable launch items in quarantine and distinguishes restored, skipped and missing items. New scans exclude installer receipts and preserve Adobe root folders while offering recognized contents individually. User LaunchAgent processes may continue after their files are moved, and restoring a file does not automatically reload its job.

The local 15 December audit recorded 113 passing tests in each of SwiftPM, Xcode Debug and Xcode Release, plus a successful unsigned universal Release build and 12 appcast tests. The exported source was compared against the audited file hashes. Its 113 SwiftPM tests and unsigned Xcode Release build were also rerun successfully before this publication. These results cover the automated checks, not a real Adobe installation.

Release verification is still incomplete. Real administrator cleanup, interruption and restore on an Adobe installation, Intel testing and the final DMG notarization and release checks remain to be done. The owner supplied a notarized 10404 app export; its signature, ticket, architectures and bundled license were verified. SwiftLint reported 67 findings (32 errors and 35 warnings). Semgrep's local quality scan had findings and a partial Swift parse; full security-rule coverage was not established. The dependency vulnerability check and Codex Security scan did not produce completed assessments. This source must not be described as fully security-verified or ready for a new official binary release.

Only source, project resources, tests, license notices and public documentation are included here. Internal audit logs, work folders, signing material and local Git history are excluded. The build instructions are in [BUILDING.md](BUILDING.md).

## Magyarul

Ez az ág a 2026. december 15-i **1.4 / 10404 munkaverzió** forrását tartalmazza. A Releases lapon továbbra is a korábbi, notarizált **1.4 / 10400** tölthető le. A 10404-hez nincs közzétett alkalmazáscsomag.

A javítások a karanténra, megszakításra, visszaállításra és hosts-kezelésre koncentrálnak. A visszaállítás külön jelzi a visszahelyezett, kihagyott és hiányzó elemeket, a nem igazolható indítófájlokat a karanténban hagyja. Az új vizsgálat kihagyja a telepítési nyugtákat, és megőrzi az Adobe gyökérmappáit. A felhasználói LaunchAgent fájljának mozgatása mellett a folyamata tovább futhat, a fájl visszahelyezése pedig nem tölti újra automatikusan a feladatot.

A helyi auditban a SwiftPM, az Xcode Debug és az Xcode Release egyaránt 113/113 teszttel zárult, a külön aláírás nélküli univerzális Release build és a 12 appcast-teszt is sikerült. A publikált forrást összevetettük az auditált fájlkivonatokkal. A valós rendszergazdai Adobe-próba, az Intel-próba és a végső DMG notarizálása még hiányzik. A tulajdonos elkészült, notarizált 10404-es appjának aláírását, jegyét, architektúráit és beágyazott licencét ellenőriztük. A publikálható forrásból külön újra lefutott a 113 SwiftPM-teszt és az aláírás nélküli Xcode Release build. A SwiftLint és a Semgrep jelzései nem mind lezártak, a teljes függőségi és Codex Security értékelés nem készült el. Ezek alapján még nem állítjuk, hogy a build teljes biztonsági ellenőrzésen átment vagy új hivatalos alkalmazáskiadásra kész.
