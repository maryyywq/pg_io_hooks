# Test pg_page_crypt with incremental backups and with a standby that existed
# before the conversion.
#
# The conversion changes the files without writing WAL.  Whatever finds the
# changed blocks through the WAL does not notice it: an incremental backup
# contains only the blocks changed since the previous backup, and
# pg_combinebackup takes all others from that one.  So a chain of backups of
# one server works if all of them were taken after its conversion, and gives a
# mixture of plaintext and ciphertext if the full backup is older.  A standby, in
# contrast, only replays WAL, which is plaintext, and is not affected.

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

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1, extra => ['--data-checksums']);
$primary->append_conf('postgresql.conf', "summarize_wal = on\nautovacuum = off");
$primary->start;
# Freezing now keeps later reads from changing (and logging) all blocks.
$primary->safe_psql('postgres', 'CREATE TABLE t AS SELECT g AS id FROM generate_series(1, 100000) g');
$primary->safe_psql('postgres', 'VACUUM FREEZE t');
$primary->backup('plain_full');

my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'plain_full', has_streaming => 1);
$standby->start;
$primary->wait_for_catchup($standby);

# ---- Conversion ----
$primary->stop;
command_like(['pg_page_crypt_convert', '--encrypt', '-D', $primary->data_dir, '--key-file', $key],
	qr/encrypted\n.*take a new full backup.*\none that is not encrypted with the same key\.\n/s,
	'the tool asks for a new full backup');
$primary->append_conf('postgresql.conf', $module_conf);
$primary->start;

# ---- A standby from before the conversion stays plaintext and works ----
$primary->safe_psql('postgres', 'UPDATE t SET id = -1 WHERE id = 1');
$primary->wait_for_catchup($standby);
is($standby->safe_psql('postgres', 'SELECT count(*), min(id) FROM t'), '100000|-1',
	'a plaintext standby follows the encrypted primary');
$standby->stop;
command_fails_like(['pg_page_crypt_convert', '--encrypt', '-D', $standby->data_dir, '--key-file', $key],
	qr/is a standby, which cannot be converted/, 'the tool refuses a standby');

# ---- Full and incremental backup after the conversion ----
sub incremental_backup
{
	my ($name, $prior) = @_;
	$primary->backup($name,
		backup_options => [ '--no-verify-checksums', '--incremental',
			$primary->backup_dir . "/$prior/backup_manifest" ]);
}
$primary->backup('full', backup_options => ['--no-verify-checksums']);
$primary->safe_psql('postgres', 'UPDATE t SET id = -2 WHERE id = 2');
incremental_backup('incr', 'full');

my $restored = PostgreSQL::Test::Cluster->new('restored');
$restored->init_from_backup($primary, 'incr', combine_with_prior => ['full']);
$restored->start;
is($restored->safe_psql('postgres', 'SELECT count(*), min(id) FROM t'), '100000|-2',
	'an incremental backup is restored if the full backup is encrypted too');
$restored->stop;

# ---- An incremental backup based on one from before the conversion ----
incremental_backup('incr_mixed', 'plain_full');
my $mixed = PostgreSQL::Test::Cluster->new('mixed');
$mixed->init_from_backup($primary, 'incr_mixed', combine_with_prior => ['plain_full']);
$mixed->start;
my ($ret, $out, $err) = $mixed->psql('postgres', 'SELECT count(*) FROM t');
isnt($ret, 0, 'a chain of backups across the conversion is not usable');
like($err, qr/invalid page/, 'its old blocks are in the wrong form');
$mixed->stop;

# ---- The way back ----
$primary->stop;
command_like(['pg_page_crypt_convert', '--decrypt', '-D', $primary->data_dir, '--key-file', $key],
	qr/decrypted\n.*take a new full backup.*\none that is encrypted\.\n/s,
	'after decryption the tool warns about encrypted clusters');

done_testing();
