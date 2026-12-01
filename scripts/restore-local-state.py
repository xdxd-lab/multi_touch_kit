"""Restore a legacy MultiTouchKit backup without extracting ZIP paths."""

import argparse
from contextlib import contextmanager, nullcontext
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import time
import unicodedata
from uuid import uuid4
import zipfile


ROOT = "MultiTouchKit-local-state"
MANIFEST = ("MANIFEST.txt",)
DIGEST_ROW = re.compile(r"([0-9a-f]{64})  (.+)")
BACKUP_METADATA = ("建立時間：", "機器：", "還原：")
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
CHUNK_SIZE = 1024 * 1024
MAX_ENTRIES = 100_000
MAX_PATH_BYTES = 1024
MAX_MANIFEST_BYTES = 16 * 1024 * 1024
MAX_EXPANDED_BYTES = 16 * 1024 * 1024 * 1024


class RestoreError(Exception):
    """An invalid archive, manifest, or destination."""


def path_parts(path):
    parts = tuple(path.split("/"))
    if (
        len(path.encode("utf-8")) >= MAX_PATH_BYTES
        or any(part in ("", ".", "..") for part in parts)
        or "\\" in path
        or any(ord(char) < 32 or ord(char) == 127 for char in path)
    ):
        raise ValueError(path)
    return parts


def entry_name(entry):
    name = entry.orig_filename
    if entry.flag_bits & 0x800:
        return name
    # Legacy macOS zip -X wrote UTF-8 bytes without setting the ZIP UTF-8 flag.
    try:
        return name.encode("cp437").decode("utf-8")
    except UnicodeDecodeError:
        return name


def index_archive(archive):
    members = archive.infolist()
    if len(members) > MAX_ENTRIES or sum(entry.file_size for entry in members) > MAX_EXPANDED_BYTES:
        raise RestoreError("ZIP 超過可還原的項目數或展開總大小")
    entries = {}
    nodes = {}
    for entry in members:
        name = entry_name(entry)
        is_directory = entry.is_dir()
        try:
            parts = path_parts(name.removesuffix("/") if is_directory else name)
        except ValueError:
            raise RestoreError(f"ZIP 路徑無效：{name!r}") from None
        root, *relative = parts
        relative = tuple(relative)
        in_backup = root == ROOT and (
            (not relative and is_directory)
            or (relative == MANIFEST and not is_directory)
            or (relative[:1] == ("home",) and (len(relative) > 1 or is_directory))
        )
        mode = entry.external_attr >> 16
        expected_type = stat.S_IFDIR if is_directory else stat.S_IFREG
        if (
            not in_backup
            or stat.S_IFMT(mode) not in (0, expected_type)
            or (is_directory and entry.file_size != 0)
            or relative in entries
        ):
            raise RestoreError(f"ZIP 路徑、類型或重複項目無效：{name!r}")
        # Track implicit directories too. Reject collisions on common macOS filesystems.
        equivalent = tuple(unicodedata.normalize("NFD", part.casefold()) for part in parts)
        for depth in range(1, len(parts) + 1):
            node = (parts[:depth], depth < len(parts) or is_directory)
            if nodes.setdefault(equivalent[:depth], node) != node:
                raise RestoreError(f"ZIP 路徑衝突：{name!r}")
        entries[relative] = entry

    if MANIFEST not in entries:
        raise RestoreError("ZIP 缺少 MANIFEST.txt")
    if entries[MANIFEST].file_size > MAX_MANIFEST_BYTES:
        raise RestoreError("ZIP 中的 MANIFEST.txt 過大")
    # Opening checks each local header against its central directory entry.
    # None of these streams is read before the archive structure passes.
    for entry in entries.values():
        with archive.open(entry):
            pass
    return entries


def read_manifest(archive, entries):
    records = {}
    with archive.open(entries[MANIFEST]) as manifest:
        for number, raw_line in enumerate(manifest, 1):
            try:
                line = raw_line.decode("utf-8").removesuffix("\n")
                row = DIGEST_ROW.fullmatch(line)
                if row is None:
                    if not records and (not line or line.startswith(("#", *BACKUP_METADATA))):
                        continue
                    raise ValueError
                digest, path = row.groups()
                parts = path_parts(path)
                if (
                    len(parts) < 2
                    or parts[0] != "home"
                    or parts in records
                    or parts not in entries
                    or entries[parts].is_dir()
                ):
                    raise ValueError
            except ValueError:
                raise RestoreError(f"MANIFEST 第 {number} 行無效") from None
            records[parts] = digest
    if not records:
        raise RestoreError("MANIFEST 沒有檔案紀錄")
    return records


@contextmanager
def parent_directory(home_fd, destination, create=False):
    current = os.dup(home_fd)
    try:
        for component in destination[:-1]:
            try:
                try:
                    child = os.open(component, DIRECTORY_FLAGS, dir_fd=current)
                except FileNotFoundError:
                    if not create:
                        yield None
                        return
                    try:
                        os.mkdir(component, mode=0o700, dir_fd=current)
                    except FileExistsError:
                        pass
                    child = os.open(component, DIRECTORY_FLAGS, dir_fd=current)
            except OSError as error:
                raise RestoreError(f"目的地目錄無法安全開啟：{'/'.join(destination)!r}") from error
            os.close(current)
            current = child
        yield current
    finally:
        os.close(current)


def regular_file_exists(directory, name):
    if directory is None:
        return False
    try:
        metadata = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        return False
    if not stat.S_ISREG(metadata.st_mode):
        raise RestoreError(f"目的地不是一般檔案：{name!r}")
    return True


def verify_file(archive, entry, path, expected_digest):
    digest = hashlib.sha256()
    output = path.open("xb") if path is not None else nullcontext()
    with output as staged, archive.open(entry) as source:
        while chunk := source.read(CHUNK_SIZE):
            digest.update(chunk)
            if staged is not None:
                staged.write(chunk)
    if digest.hexdigest() != expected_digest:
        raise RestoreError(f"SHA-256 驗證失敗：{entry.filename!r}")


def install_file(directory, name, staged, entry, force):
    temporary = f".mtk-restore-{uuid4().hex}"
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
    try:
        with os.fdopen(fd, "wb") as output, staged.open("rb") as source:
            shutil.copyfileobj(source, output, CHUNK_SIZE)
            output.flush()
            mode = entry.external_attr >> 16
            if mode:
                os.fchmod(fd, mode & 0o777)
            timestamp = time.mktime((*entry.date_time, 0, 0, -1))
            os.utime(fd, (timestamp, timestamp))
        if force:
            regular_file_exists(directory, name)
            os.replace(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
            temporary = None
        else:
            try:
                os.link(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
            except FileExistsError:
                regular_file_exists(directory, name)
                return False
        return True
    finally:
        if temporary is not None:
            os.unlink(temporary, dir_fd=directory)


def restore(archive, home, home_fd, force, dry_run):
    entries = index_archive(archive)
    records = read_manifest(archive, entries)
    for parts in records:
        with parent_directory(home_fd, parts[1:]) as directory:
            regular_file_exists(directory, parts[-1])

    restored = skipped = 0
    workspace = nullcontext() if dry_run else tempfile.TemporaryDirectory(prefix="mtk-restore-")
    with workspace as stage:
        # Use internally generated staging names. All hashes pass before any HOME write.
        for index, (parts, digest) in enumerate(records.items()):
            staged = Path(stage) / str(index) if stage is not None else None
            verify_file(archive, entries[parts], staged, digest)
        for index, parts in enumerate(records):
            destination = parts[1:]
            label = os.path.join(home, *destination)
            with parent_directory(home_fd, destination, create=not dry_run) as directory:
                exists = regular_file_exists(directory, destination[-1])
                if exists and not force:
                    did_restore = False
                elif dry_run:
                    print(f"會還原：{label}")
                    did_restore = True
                else:
                    did_restore = install_file(
                        directory, destination[-1], Path(stage) / str(index), entries[parts], force
                    )
                if did_restore:
                    restored += 1
                else:
                    print(f"略過（已存在）：{label}")
                    skipped += 1
    suffix = "（dry run，未寫入）" if dry_run else ""
    print(f"完成：還原 {restored} 個檔案，略過 {skipped} 個{suffix}")


def main():
    parser = argparse.ArgumentParser(prog="restore-local-state.sh", description="還原 MultiTouchKit 備份")
    parser.add_argument("--force", action="store_true", help="覆蓋已存在的一般檔案")
    parser.add_argument("--dry-run", action="store_true", help="驗證並列出將還原的檔案")
    parser.add_argument("archive", metavar="備份 zip")
    args = parser.parse_args()
    home = os.environ.get("HOME", "")
    if not os.path.isabs(home):
        parser.error("HOME 必須是絕對路徑")
    try:
        with zipfile.ZipFile(args.archive) as archive:
            home_fd = os.open(os.path.normpath(home), DIRECTORY_FLAGS)
            try:
                restore(archive, home, home_fd, args.force, args.dry_run)
            finally:
                os.close(home_fd)
    except (zipfile.BadZipFile, NotImplementedError, RuntimeError, UnicodeError) as error:
        print(f"ZIP 讀取失敗：{error}", file=sys.stderr)
        return 1
    except (RestoreError, OSError, ValueError) as error:
        print(f"還原失敗：{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
