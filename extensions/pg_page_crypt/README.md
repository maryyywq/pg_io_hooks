# pg_page_crypt

Transparent encryption of relation files in PostgreSQL, built on the smgr I/O
transformation hooks from `patches/`.

Blocks of user relations are encrypted with AES-256-XTS when they are written
and decrypted when they are read, so data files on disk (including copies in
backups) are unreadable without the key. The server, applications and
queries work as usual.

This is a prototype. Key management is deliberately simple and the module is
not meant for production use.

## Requirements

- PostgreSQL 17, 18 or 19 with the matching patch series from
  `../../patches/` applied
- OpenSSL development files (`libssl-dev` on Debian and Ubuntu); the
  `Makefile` stops with a message if they are missing. The server itself
  does not need to be built with OpenSSL, and `pg_io_audit` does not need it
  at all.
- Data checksums enabled in the cluster (the default of `initdb` since
  PostgreSQL 18; use `initdb --data-checksums` on 17)

## Build and install

```
make PG_CONFIG=/path/to/pg_config
make PG_CONFIG=/path/to/pg_config install
```

This installs the module `pg_page_crypt` and the tool
`pg_page_crypt_convert`.

## Setup

1. Create a key: 128 hexadecimal characters (two different 256-bit AES
   keys) in a file that is not accessible to group or others:

   ```
   umask 077
   openssl rand -hex 64 > /path/to/pg_page_crypt.key
   ```

   Do not keep the file in the data directory: `pg_basebackup` would copy the
   key into every backup, next to the data it protects.

2. Stop the cluster cleanly and convert it. Take a backup first: the
   conversion is done in place and is not crash safe.

   ```
   pg_page_crypt_convert --encrypt -D $PGDATA --key-file /path/to/pg_page_crypt.key
   ```

3. Configure the server and start it:

   ```
   shared_preload_libraries = 'pg_page_crypt'
   pg_page_crypt.key_file = '/path/to/pg_page_crypt.key'
   ```

The server refuses to start if the cluster has not been converted, if the key
does not match the one used for conversion, if data checksums are disabled,
or if an earlier conversion did not finish. These checks are made by the
module: a server that does not load it starts on an encrypted or partly
converted cluster without a warning. So if a conversion was interrupted,
restore the backup before you start any server.

4. Take a new full backup, and rebuild the standbys that should be encrypted
   from it (see [below](#backups-and-standbys-from-before-the-conversion)).

To go back, stop the cluster cleanly, remove the module from
`shared_preload_libraries` and run
`pg_page_crypt_convert --decrypt -D $PGDATA --key-file ...`.

**Never run `pg_checksums --enable` on an encrypted cluster.** It writes
checksums into the encrypted blocks and makes them unreadable; only a backup
helps then. If checksums were disabled after the conversion, the server
refuses to start, and nothing is lost yet: run
`pg_page_crypt_convert --decrypt` (it works without checksums), then
`pg_checksums --enable`, then `pg_page_crypt_convert --encrypt`.

The tool uses the `pg_controldata` installed next to it, or else the one in
`PATH`. It refuses to run if the server is running or was not shut down
cleanly. While it works it holds `postmaster.pid`, the lock file of the
server, so no server can start on the cluster. If the tool is killed with
`SIGKILL`, the file remains; the server removes it at the next start, but
before another run of the tool you have to remove it yourself. Before it changes anything, it
reads all files, and stops if one cannot be converted, if a page is not valid
(its header or checksum is wrong), or if a tablespace is not available (for
example because its file system is not mounted). So the tool reads the data
twice.

**Do not start the server without the module while the cluster is
encrypted.** Nothing prevents it, and what the server writes then is
plaintext, which it cannot read once the module is loaded again. `--decrypt`
notices such pages, names the files and changes nothing. To continue, save the
data of the affected tables with `pg_dump -t`, drop them, and run the tool
again. How to start the server for the dump depends on the table:

- A table that was created or completely rewritten without the module can be
  read only **without** it.
- A table that was already encrypted and got some plaintext pages needs the
  module: without it, its old rows cannot be read. The file that the tool names
  can also belong to the TOAST table or an index of such a table, for example
  after `ALTER TABLE ... ADD COLUMN` without the module. If the plaintext pages
  prevent the dump, restore the table from a backup.

**Do not drop a table until its dump has succeeded.**

### Backups and standbys from before the conversion

The conversion, in either direction, changes the files without writing WAL.
What relies on the WAL to find changed blocks does not notice it, and
**mixes plaintext and ciphertext without reporting an error**:

- **Incremental backups.** All backups of a chain must come from servers in
  the same form (encrypted with the same key, or all plaintext), and none may
  be from before the conversion of its server. So take a new full backup after
  the conversion, and do not combine backups of an encrypted primary with
  those of a plaintext standby. Otherwise `pg_combinebackup` and
  `pg_verifybackup` succeed, but the tables in the restored cluster cannot be
  read.
- **`pg_rewind`.** Use it only if both clusters are encrypted with the same
  key, or both are not encrypted. Otherwise it reports success, but the
  rewound cluster cannot be read; build it again from a base backup.

Standbys and full backups are not affected, but keep the form they have. A
plaintext standby follows an encrypted primary without the module, as the WAL
is plaintext. Backups taken from such a standby are plaintext too, also after
the conversion of the primary. The tool does not convert standbys; to get an
encrypted one, build it from a new base backup of the encrypted primary.

## Example

A table in a cluster without the extension is stored as plaintext:

```
$ psql -c "CREATE TABLE secrets (v text);
           INSERT INTO secrets VALUES ('card 4111-1111-1111-1111'); CHECKPOINT;"
$ psql -At -c "SELECT pg_relation_filepath('secrets')"
base/5/16384
$ grep -a -c 'card 4111' $PGDATA/base/5/16384
1
```

After the conversion the file no longer contains the text, while queries
return it as before, and new data is written encrypted too:

```
$ pg_ctl stop
$ pg_page_crypt_convert --encrypt -D $PGDATA --key-file /path/to/pg_page_crypt.key
pg_page_crypt_convert: 3 files, 2 blocks encrypted
...
$ grep -a -c 'card 4111' $PGDATA/base/5/16384
0
$ pg_ctl start      # with the module configured, see Setup
$ psql -c "SELECT * FROM secrets"
            v
--------------------------
 card 4111-1111-1111-1111
(1 row)
$ psql -c "INSERT INTO secrets VALUES ('card 5500-0000-0000-0004'); CHECKPOINT;"
$ grep -a -c 'card 5500' $PGDATA/base/5/16384
0
```

## What is encrypted

- All forks of relations with a file number of 16384 or more: user tables,
  indexes, sequences, TOAST tables, materialized views, and system catalogs
  that a command such as `VACUUM FULL` has given a new file (shared catalogs
  in `global/` included).
- In all tablespaces. The conversion tool processes only this server
  version's subdirectory of a tablespace location and leaves those of other
  clusters alone.
- Blocks that consist only of zeroes are never transformed (that is how new,
  unused pages look on disk).

## Limitations

- **System catalogs are not encrypted.** Their files have file numbers below
  16384 (until a command such as `VACUUM FULL` rewrites them).
- **WAL is not encrypted.** Full-page images and records contain plaintext.
  Neither are SLRU files (`pg_xact` and others), temporary files and
  server logs.
- **No authentication.** XTS does not detect tampering by itself; corruption is
  noticed only through page checksums, a 16-bit value, which is why data
  checksums are required.
- **The encryption is deterministic** (as usual for XTS disk encryption):
  comparing two copies of a file from different moments shows which 16-byte
  parts of a block changed. The position used by the cipher is the file
  number and block number only, without the fork, database or tablespace,
  so equal blocks at the same position in the forks of one relation, or in
  relations of different databases with the same file number, give equal
  ciphertext. This is required because the server copies such files without
  decrypting them (resetting unlogged relations, `CREATE DATABASE ... STRATEGY
  = FILE_COPY`, `ALTER DATABASE ... SET TABLESPACE`). See
  [docs/limitations.md](../../docs/limitations.md).
- **Tools that read relation files directly** see ciphertext, because the
  page header is encrypted too:
  - `pg_checksums --check` reports every encrypted block as a checksum
    failure, and `pg_checksums --enable` damages the encrypted files (see
    [Setup](#setup)).
  - `pg_basebackup` works and its copy contains the state file, so a standby
    or restored copy needs the same module and key. Use it with
    `--no-verify-checksums`: it cannot verify encrypted pages, and on a
    large cluster it can report false checksum failures. The option also
    turns off the check of the system catalogs, which are not encrypted (see
    [docs/limitations.md](../../docs/limitations.md#pg_basebackup-and-checksums)).
  - `pg_combinebackup` works if all backups of the chain come from servers in
    the same form, and none is from before the conversion (see
    [above](#backups-and-standbys-from-before-the-conversion)).
  - `pg_rewind` works if both clusters are encrypted: it copies blocks of the same relation files and
    block numbers, which the same key decrypts. The rewound server needs
    the same module and key, as a standby does.
  - `pg_upgrade` (tested from 17 and 18 to 19) works when the new cluster
    is converted with the same key before the upgrade: it keeps the file
    numbers of user relations and copies their files as they are. See
    [docs/limitations.md](../../docs/limitations.md#behavior-of-postgresql-tools-with-an-encrypted-cluster).
- **Key handling is minimal:** a key file, no rotation. A standby needs the
  same key and the same configuration.

## Tests

```
make installcheck
```

runs the TAP tests against the installed server and module:

- `t/001_crypt.pl`: conversion in both directions, reading and writing,
  crash recovery, unlogged relations, `VACUUM FULL`, `CLUSTER`,
  `CREATE DATABASE`, wrong key and missing conversion;
- `t/002_replication.pl`: base backup, standby, promotion;
- `t/003_tool.pl`: the conversion tool with tablespaces, with shared catalogs
  rewritten before the conversion, with a data directory path that contains
  a quote, moving encrypted data between tablespaces, and refusing files with
  damaged pages or pages written without the module;
- `t/004_rewind.pl`: `pg_rewind` of a failed-over primary, from the data
  directory and from a running server of the new primary;
- `t/005_crash_under_load.pl`: crashes during a `pgbench` write workload,
  checked with the `pgbench` balances and `amcheck`;
- `t/006_checksums.pl`: checksums disabled before and after the conversion,
  and false checksum failures of `pg_basebackup`;
- `t/007_backup.pl`: incremental backups with a full backup from after and
  from before the conversion, and a standby from before the conversion.

The upgrade test is in [`tests/upgrade`](../../tests/upgrade), because it
needs two PostgreSQL versions.
