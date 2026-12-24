# Test pg_page_crypt_convert in less common situations: a shared catalog
# rewritten before the conversion, tablespaces (including a directory of
# another server version in the same location), a data directory path that
# would need quoting in a shell, and moving encrypted data between
# tablespaces.  Also that it changes nothing if a tablespace is missing or if
# a file has pages that are damaged or in the wrong form.

use strict;
use warnings FATAL => 'all';
use File::Path qw(make_path);
use IPC::Run;
use Time::HiRes qw(usleep);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $marker = 'pg-page-crypt-plaintext-marker';

my $tmp = PostgreSQL::Test::Utils::tempdir;
my $key = "$tmp/key.hex";
{
	my $hex = join '', map { sprintf '%02x', int(rand(256)) } 1 .. 64;
	open my $fh, '>', $key or die "could not write $key: $!";
	print $fh "$hex\n";
	close $fh;
	chmod 0600, $key;
}

sub raw_has_marker
{
	my ($datadir, $path) = @_;
	return index(slurp_file("$datadir/$path"), $marker) >= 0;
}

my $tsdir = PostgreSQL::Test::Utils::tempdir;
my $node = PostgreSQL::Test::Cluster->new('tool');
$node->init(extra => ['--data-checksums']);
$node->start;

# A table in a tablespace, and a shared catalog with a new file number.
$node->safe_psql('postgres', "CREATE TABLESPACE ts LOCATION '$tsdir'");
$node->safe_psql('postgres', qq{
CREATE TABLE in_ts (id int, v text) TABLESPACE ts;
INSERT INTO in_ts SELECT g, '$marker ' || g FROM generate_series(1, 2000) g;
});
$node->safe_psql('postgres', 'VACUUM FULL pg_database');
my $pgdb_path = $node->safe_psql('postgres', "SELECT pg_relation_filepath('pg_database')");
like($pgdb_path, qr{^global/\d+$}, 'pg_database has a new file in global/');
cmp_ok((split m{/}, $pgdb_path)[1], '>=', 16384,
	'the new file of pg_database has a file number that gets encrypted');
my $ts_path = $node->safe_psql('postgres', "SELECT pg_relation_filepath('in_ts')");
my $datadir = $node->data_dir;
$node->stop;

ok(raw_has_marker($datadir, $ts_path), 'baseline: the table in the tablespace is plaintext');
my $pgdb_before = slurp_file("$datadir/$pgdb_path");

# Another cluster's directory in the same tablespace location must be left
# alone (for example after pg_upgrade from an older version).
my $foreign_dir = "$tsdir/PG_16_202307071/16384";
make_path($foreign_dir);
my $foreign_file = "$foreign_dir/16999";
{
	open my $fh, '>', $foreign_file or die "could not write $foreign_file: $!";
	print $fh substr($marker x 1000, 0, 8192);
	close $fh;
}
my $foreign_before = slurp_file($foreign_file);

# Reach the data directory through a path with a quote and a space, which
# would break a command built for a shell.
my $odd_path = "$tmp/it's data";
symlink($datadir, $odd_path) or die "could not create symlink: $!";

# A tablespace that is not available must stop the tool before it changes
# anything: skipped files would stay plaintext, and the server would later
# take them for ciphertext.
my $convert = ['pg_page_crypt_convert', '--encrypt', '-D', $datadir, '--key-file', $key];
rename($tsdir, "$tsdir.away") or die "could not rename $tsdir: $!";
command_fails_like($convert, qr/could not stat .*pg_tblspc/,
	'a tablespace with a missing location is refused');
mkdir $tsdir or die "could not create $tsdir: $!";
command_fails_like($convert, qr/is its file system mounted/,
	'a tablespace with an empty location is refused');
rmdir $tsdir or die "could not remove $tsdir: $!";
rename("$tsdir.away", $tsdir) or die "could not rename $tsdir.away: $!";

# The same for a file that cannot be converted completely.
my $partial = "$datadir/base/1/99999";
append_to_file($partial, 'not a whole block');
command_fails_like($convert, qr/partial block/, 'a file with a partial block is refused');
unlink $partial or die "could not remove $partial: $!";

# And for a page with a wrong checksum; the second call restores it.
$node->corrupt_page_checksum($ts_path, 0);
command_fails_like($convert, qr/\Q$ts_path\E": 1 invalid pages, the first is block 0\n.*the cluster was not changed/s,
	'a file with a damaged page is refused');
$node->corrupt_page_checksum($ts_path, 0);

# A page whose checksum matches, but whose header is not sane: set all bits of
# pd_flags and let pg_checksums compute the checksum.  A page in the wrong
# form can have a matching checksum by chance.
my $ts_before = slurp_file("$datadir/$ts_path");
{
	open my $fh, '+<:raw', "$datadir/$ts_path" or die "could not open $ts_path: $!";
	seek $fh, 10, 0;
	print $fh "\xff\xff";
	close $fh or die "could not write $ts_path: $!";
}
system_or_bail('pg_checksums', '--disable', '--no-sync', '-D', $datadir);
system_or_bail('pg_checksums', '--enable', '--no-sync', '-D', $datadir);
command_fails_like($convert, qr/\Q$ts_path\E": 1 invalid pages, the first is block 0\n/,
	'a page with an invalid header and a matching checksum is refused');
{
	open my $fh, '>:raw', "$datadir/$ts_path" or die "could not open $ts_path: $!";
	print $fh $ts_before;
	close $fh or die "could not write $ts_path: $!";
}

is(slurp_file("$datadir/$pgdb_path"), $pgdb_before, 'the refused runs changed no files');
ok(!-e "$datadir/pg_page_crypt.converting" && !-e "$datadir/pg_page_crypt.state",
	'the refused runs left no marker or state file');

command_ok(['pg_page_crypt_convert', '--encrypt', '-D', $odd_path, '--key-file', $key],
	'encrypt through a path that needs quoting');
ok(!raw_has_marker($datadir, $ts_path), 'the table in the tablespace is encrypted');
isnt(slurp_file("$datadir/$pgdb_path"), $pgdb_before,
	'the file of pg_database in global/ is encrypted');
is(slurp_file($foreign_file), $foreign_before,
	"another server version's tablespace directory is not touched");

$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'pg_page_crypt'
pg_page_crypt.key_file = '$key'
});
$node->start;

is($node->safe_psql('postgres', 'SELECT count(*) > 0 FROM pg_database'), 't',
	'a shared catalog rewritten before the conversion is readable');
is($node->safe_psql('postgres', "SELECT count(*) FROM in_ts WHERE v LIKE '$marker%'"), '2000',
	'the table in the tablespace is readable');

# Moving encrypted data between tablespaces.
$node->safe_psql('postgres', 'ALTER TABLE in_ts SET TABLESPACE pg_default');
is($node->safe_psql('postgres', 'SELECT sum(id) FROM in_ts'), '2001000',
	'ALTER TABLE ... SET TABLESPACE works');

$node->safe_psql('postgres', 'CREATE DATABASE db2');
$node->safe_psql('db2', qq{
CREATE TABLE t (id int, v text);
INSERT INTO t SELECT g, '$marker ' || g FROM generate_series(1, 1000) g;
});
# ALTER DATABASE ... SET TABLESPACE copies the files without the storage
# manager, so the encryption must not depend on the tablespace.
$node->safe_psql('postgres', 'ALTER DATABASE db2 SET TABLESPACE ts');
is($node->safe_psql('db2', 'SELECT sum(id) FROM t'), '500500',
	'ALTER DATABASE ... SET TABLESPACE works');
my $db2_path = $node->safe_psql('db2', "SELECT pg_relation_filepath('t')");
like($db2_path, qr{^pg_tblspc/}, 'the database is now in the tablespace');

$node->restart;
is($node->safe_psql('db2', 'SELECT sum(id) FROM t'), '500500', 'data is readable after a restart');
$node->safe_psql('postgres', 'CHECKPOINT');
ok(!raw_has_marker($datadir, $db2_path), 'the moved database is stored encrypted');
$node->stop;

# Decrypt everything, including the tablespace and global/.
command_ok(['pg_page_crypt_convert', '--decrypt', '-D', $odd_path, '--key-file', $key],
	'decrypt through a path that needs quoting');
is(slurp_file($foreign_file), $foreign_before,
	"another server version's tablespace directory is still not touched");

$node->append_conf('postgresql.conf', "shared_preload_libraries = ''");
$node->start;
is($node->safe_psql('postgres', 'SELECT count(*) > 0 FROM pg_database'), 't',
	'the shared catalog is readable after decryption');
is($node->safe_psql('db2', 'SELECT sum(id) FROM t'), '500500',
	'the database in the tablespace is readable after decryption');
ok(raw_has_marker($datadir, $db2_path), 'the files are plaintext again');
$node->stop;

# ---- Pages written without the module in an encrypted cluster ----
#
# The server also starts without the module, and then writes plaintext.
# Decrypting such pages would destroy them, so the tool must notice.
my $mixed = PostgreSQL::Test::Cluster->new('mixed');
$mixed->init(extra => ['--data-checksums']);
# Autovacuum would only add errors about unreadable tables to the log.
$mixed->append_conf('postgresql.conf', 'autovacuum = off');
$mixed->start;
$mixed->safe_psql('postgres', 'CREATE TABLE t AS SELECT g AS id FROM generate_series(1, 5000) g; VACUUM t');
$mixed->stop;
my $decrypt = ['pg_page_crypt_convert', '--decrypt', '-D', $mixed->data_dir, '--key-file', $key];
command_ok(['pg_page_crypt_convert', '--encrypt', '-D', $mixed->data_dir, '--key-file', $key],
	'encrypt a cluster');
$mixed->start;
$mixed->safe_psql('postgres', 'CREATE TABLE plain AS SELECT g AS id FROM generate_series(1, 5000) g; VACUUM plain');
my $plain_path = $mixed->safe_psql('postgres', "SELECT pg_relation_filepath('plain')");
$mixed->stop;
my $plain_before = slurp_file($mixed->data_dir . "/$plain_path");
command_fails_like($decrypt, qr/\Q$plain_path\E": \d+ invalid pages.*written without pg_page_crypt/s,
	'decryption refuses pages written without the module');
is(slurp_file($mixed->data_dir . "/$plain_path"), $plain_before, 'the plaintext file was not changed');
ok(!-e $mixed->data_dir . '/pg_page_crypt.converting', 'the refused decryption left no marker');

# The way out: save the data of that table without the module and drop it.
$mixed->start;
is($mixed->safe_psql('postgres', 'SELECT sum(id) FROM plain'), '12502500',
	'the table is still readable without the module');
$mixed->safe_psql('postgres', 'DROP TABLE plain');
$mixed->stop;
command_ok($decrypt, 'decryption works once the table is gone');
$mixed->start;
is($mixed->safe_psql('postgres', 'SELECT sum(id) FROM t'), '12502500', 'the encrypted table is intact');
$mixed->stop;

# ---- A table with both encrypted and plaintext files ----
#
# Adding a column without the module creates a plaintext TOAST table, while
# the rows of the table itself stay encrypted.
command_ok(['pg_page_crypt_convert', '--encrypt', '-D', $mixed->data_dir, '--key-file', $key],
	'encrypt the cluster again');
$mixed->start;
$mixed->safe_psql('postgres', 'ALTER TABLE t ADD COLUMN v text');
my $toast_path = $mixed->safe_psql('postgres', q{
SELECT pg_relation_filepath(i.indexrelid)
FROM pg_class c JOIN pg_index i ON i.indrelid = c.reltoastrelid WHERE c.relname = 't'});
$mixed->stop;
command_fails_like($decrypt, qr/\Q$toast_path\E": \d+ invalid pages/,
	'decryption refuses the plaintext TOAST index of an encrypted table');

# The old rows can be saved only with the module.
my $dump = ['pg_dump', '--table', 't', '--file', "$tmp/t.sql", 'postgres'];
$mixed->start;
$mixed->command_fails_like($dump, qr/invalid page/, 'the table cannot be dumped without the module');
$mixed->stop;
$mixed->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'pg_page_crypt'
pg_page_crypt.key_file = '$key'
});
$mixed->start;
$mixed->command_ok($dump, 'the table can be dumped with the module');
$mixed->safe_psql('postgres', 'DROP TABLE t');
$mixed->stop;
command_ok($decrypt, 'decryption works once the mixed table is gone');
$mixed->append_conf('postgresql.conf', "shared_preload_libraries = ''");
$mixed->start;
$mixed->command_ok(['psql', '--no-psqlrc', '--quiet', '--file', "$tmp/t.sql", 'postgres'],
	'the dump is restored');
is($mixed->safe_psql('postgres', 'SELECT sum(id) FROM t'), '12502500', 'the old rows are saved');
$mixed->stop;

# ---- No server can start while the tool is working ----
my $busy = PostgreSQL::Test::Cluster->new('busy');
$busy->init(extra => ['--data-checksums']);
$busy->start;
# Large enough that the tool is still running when it is stopped below.
$busy->safe_psql('postgres', 'CREATE TABLE t AS SELECT g AS id FROM generate_series(1, 2000000) g');
$busy->stop;
my $lock = $busy->data_dir . '/postmaster.pid';
# Ignore hangups in the tool, like nohup does.
my ($tool, $tool_out, $tool_err);
{
	local $SIG{HUP} = 'IGNORE';
	$tool = IPC::Run::start(
		['pg_page_crypt_convert', '--encrypt', '-D', $busy->data_dir, '--key-file', $key],
		'>', \$tool_out, '2>', \$tool_err);
}
for (1 .. 100 * $PostgreSQL::Test::Utils::timeout_default)
{
	last if -s $lock;
	usleep(10_000);
}
my ($tool_pid) = slurp_file($lock) =~ /^-(\d+)$/m;
kill 'STOP', $tool_pid or die "could not stop the tool: $!";
ok(!$busy->start(fail_ok => 1), 'the server does not start while the tool is working');
like(slurp_file($busy->logfile), qr/lock file "postmaster.pid" already exists/,
	'the error mentions the lock file');
command_fails_like(['pg_page_crypt_convert', '--encrypt', '-D', $busy->data_dir, '--key-file', $key],
	qr/another run of this tool is active/, 'a second run of the tool is refused');
# If the tool did not ignore the hangup, it would die as soon as it continues.
kill 'HUP', $tool_pid;
kill 'CONT', $tool_pid;
ok($tool->finish, 'the tool finishes its work despite a hangup, if hangups were ignored')
  or diag $tool_err;
ok(!-e $lock, 'the tool removes its lock file');

done_testing();
