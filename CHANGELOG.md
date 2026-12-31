## 2.0.0

> Note: This release has breaking changes.

 - **FIX**: stream reads in bounded chunks and honor pause backpressure ([#11](https://github.com/jtmcdole/tail_file/issues/11)). ([61890379](https://github.com/jtmcdole/tail_file/commit/61890379e8434558d93fba72f1762716c47d18a6))
 - **FIX**: prevent close() hangs and stream lifecycle resource leaks ([#6](https://github.com/jtmcdole/tail_file/issues/6)). ([1119c5c2](https://github.com/jtmcdole/tail_file/commit/1119c5c271bf988863ad348de501cb4179394a8b))
 - **FEAT**: open Windows files with FILE_SHARE_DELETE for tail -F rotation ([#14](https://github.com/jtmcdole/tail_file/issues/14)). ([6d1f0231](https://github.com/jtmcdole/tail_file/commit/6d1f023101d3fac97484d2e63f200893de24296c))
 - **FEAT**: normalize watch paths, follow symlinks, and follow log rotations ([#8](https://github.com/jtmcdole/tail_file/issues/8)). ([a4033a35](https://github.com/jtmcdole/tail_file/commit/a4033a35446ef549027a7e187d8d4c0bc6d3bab3))
 - **DOCS**: update README for 2.0.0 API and fix dartdoc warning ([#15](https://github.com/jtmcdole/tail_file/issues/15)). ([de00cd38](https://github.com/jtmcdole/tail_file/commit/de00cd382667b3797b774c7dec97effdd5a558c4))
 - **BREAKING** **FEAT**: fix truncation handling and replace seekToEnd with TailPosition ([#7](https://github.com/jtmcdole/tail_file/issues/7)). ([0603e4e7](https://github.com/jtmcdole/tail_file/commit/0603e4e72edaab081e5224213e62414d6d8cb48f))

## 1.1.2

- Fix listening to multiple files in the same windows directory.
- dartisms

## 1.1.1

- Add `bin/tailf.dart` and `executables:` for pub global activating

## 1.1.0

- Rewrite of tests as dart:io is sketchy when under test; instead we'll use
  an external process to read and write files on command.
- Tests have extra waits in them because some OSs are slow.

## 1.0.2

- I did it all for the pub points (documentation)

## 1.0.1

- Renames 

## 1.0.0

- Initial version.
