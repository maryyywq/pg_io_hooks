# Test pg_page_crypt with the tools that work on page checksums in the files:
# an encrypted cluster whose checksums were disabled with pg_checksums can be
# repaired without losing data, and pg_basebackup needs --no-verify-checksums.

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $tmp = PostgreSQL::Test::Utils::tempdir;
my $key = "$tmp/key.hex";
{
	my $hex = join '', map { sprintf '%02x', int(rand(256)) } 1 .. 64;
	open my $fh, '>', $key or die "could not write $key: $!";
	print $fh "$hex\n";
	close $fh;
	chmod 0600, $key;
}
my $module_conf = qq{
shared_preload_libraries = 'pg_page_crypt'
pg_page_crypt.key_file = '$key'
};

my $node = PostgreSQL::Test::Cluster->new('checksums');
$node->init(allows_streaming => 1, extra => ['--data-checksums']);
$node->start;
$node->safe_psql('postgres', 'CREATE TABLE t AS SELECT g AS id FROM generate_series(1, 100000) g');
my $datadir = $node->data_dir;
$node->stop;

# ---- Checksums disabled in a plaintext cluster ----
command_ok(['pg_checksums', '--no-sync', '--disable', '-D', $datadir], 'disable checksums before the conversion');
$node->append_conf('postgresql.conf', $module_conf);
ok(!$node->start(fail_ok => 1), 'the server refuses to start without checksums');
like(slurp_file($node->logfile), qr/HINT:  Run pg_checksums --enable and then pg_page_crypt_convert --encrypt/,
	'the hint for a plaintext cluster is to enable checksums');
command_ok(['pg_checksums', '--no-sync', '--enable', '-D', $datadir], 'enable checksums');
command_ok(['pg_page_crypt_convert', '--encrypt', '-D', $datadir, '--key-file', $key], 'encrypt');

# ---- Checksums disabled in an encrypted cluster ----
command_ok(['pg_checksums', '--no-sync', '--disable', '-D', $datadir], 'disable checksums after the conversion');
my $log_offset = -s $node->logfile;
ok(!$node->start(fail_ok => 1), 'the server refuses to start again');
my $log = slurp_file($node->logfile, $log_offset);
like($log, qr/pg_checksums --enable would damage the encrypted files/,
	'the error warns about pg_checksums --enable');
like($log, qr/HINT:  Run pg_page_crypt_convert --decrypt, pg_checksums --enable/,
	'the hint is to decrypt first');
command_fails_like(['pg_page_crypt_convert', '--encrypt', '-D', $datadir, '--key-file', $key],
	qr/already encrypted/, 'the tool does not suggest to enable checksums either');

# An interrupted --decrypt in this situation: decrypting again is no longer
# possible, so the server must not suggest it.
my $converting = "$datadir/pg_page_crypt.converting";
append_to_file($converting, '');
$log_offset = -s $node->logfile;
ok(!$node->start(fail_ok => 1), 'the server refuses a partly converted cluster without checksums');
$log = slurp_file($node->logfile, $log_offset);
like($log, qr/an earlier conversion of this cluster did not finish/,
	'the error reports the unfinished conversion');
unlike($log, qr/--decrypt/, 'and does not suggest to decrypt');
unlink $converting or die "could not remove $converting: $!";

# Follow the hint.
command_ok(['pg_page_crypt_convert', '--decrypt', '-D', $datadir, '--key-file', $key],
	'decrypt without checksums');
command_ok(['pg_checksums', '--no-sync', '--enable', '-D', $datadir], 'enable checksums in the decrypted cluster');
command_ok(['pg_page_crypt_convert', '--encrypt', '-D', $datadir, '--key-file', $key],
	'encrypt again');
$node->start;
is($node->safe_psql('postgres', 'SELECT sum(id) FROM t'), '5000050000', 'no data is lost');
$node->stop;

# ---- pg_basebackup ----
#
# The server verifies the checksums of pages with an LSN older than the start
# of the backup.  In an encrypted page it sees a random LSN, which is older
# with a probability of the WAL position divided by 2^64.  Move the WAL
# position to a quarter of the range, so that this is certain to happen for
# some of the several hundred blocks of the table.
command_ok(['pg_resetwal', '-l', '000000014000000000000001', '-D', $datadir],
	'move the WAL position far ahead');
$node->start;
my $backup = $node->backup_dir . '/verify';
my @basebackup = ('pg_basebackup', '--no-sync', '--checkpoint', 'fast',
	'-h', $node->host, '-p', $node->port);
command_checks_all([@basebackup, '-D', $backup], 1, [],
	[qr/checksum verification failed/, qr/checksum error occurred/],
	'pg_basebackup reports false checksum failures for encrypted pages');
command_ok([@basebackup, '--no-verify-checksums', '-D', "$backup-no"],
	'pg_basebackup --no-verify-checksums works');
is($node->safe_psql('postgres', 'SELECT sum(id) FROM t'), '5000050000',
	'the data itself is intact');
$node->stop;

done_testing();
