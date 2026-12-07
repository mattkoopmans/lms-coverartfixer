package Plugins::CoverArtFixer::CoverSaver;

# Safely writes a selected replacement cover image into the album's folder(s),
# optionally backing up existing cover files, and updates Lyrion Music Server's
# database and artwork cache so the new cover appears immediately.

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use File::Basename qw(dirname basename);
use File::Spec;
use Time::HiRes qw(time);

use Slim::Schema;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;

use Plugins::CoverArtFixer::ImageInspector;

my $log   = logger('plugin.coverartfixer');
my $prefs = preferences('plugin.coverartfixer');

my @IMAGE_EXTS = qw(jpg jpeg png gif webp bmp);

# Sanitize the configured cover base filename (without extension).
sub sanitize_base_filename {
	my ($name) = @_;
	$name = 'cover' if !defined $name;
	$name =~ s/^\s+|\s+$//g;
	# Strip any directory components
	$name = basename($name);
	# Strip trailing image extension if user typed "cover.jpg"
	$name =~ s/\.(?:jpe?g|png|gif|webp|bmp)$//i;
	# Keep only safe filename characters
	$name =~ s/[^A-Za-z0-9._-]+/_/g;
	$name =~ s/^\.+|\.+$//g;
	return ($name ne '') ? $name : 'cover';
}

# Save replacement cover art bytes for an album and update LMS DB + artwork cache.
# Parameters:
#   album_id            => numeric album ID in LMS
#   bytes_ref           => scalar ref to validated image bytes
#   image_info          => hashref from ImageInspector::inspect_bytes
#   existing_cover_path => optional path of previous cover file (for backup/cleanup)
# Returns:
#   { ok => 1, saved_paths => [...], primary_path => '...', cover_id => '...', backups => [...], width => ..., height => ..., format => ..., file_size => ... }
#   or { ok => 0, error => '...' }
sub save_cover {
	my (%args) = @_;
	my $album_id  = $args{album_id};
	my $bytes_ref = $args{bytes_ref};
	my $info      = $args{image_info};

	return { ok => 0, error => 'Invalid album ID' }
		if !defined $album_id || $album_id !~ /^\d+$/;

	return { ok => 0, error => 'No image data provided' }
		if ref($bytes_ref) ne 'SCALAR' || !defined $$bytes_ref || length($$bytes_ref) == 0;

	if (!$info || !$info->{valid} || !$info->{ext}) {
		$info = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(
			$bytes_ref,
			min_size   => 1,
			deep_check => 1,
		);
		if (!$info->{valid} || !$info->{ext}) {
			return { ok => 0, error => 'Refusing to save invalid image: ' . ($info->{reason} || 'unknown error') };
		}
	}

	my $tracks = _fetch_album_tracks($album_id);
	if (!@$tracks) {
		return { ok => 0, error => 'No local audio tracks found for this album in Lyrion Music Server.' };
	}

	# Collect unique directories containing tracks of this album
	my (@all_dirs, %seen_dir);
	for my $t (@$tracks) {
		my $path = Slim::Utils::Misc::pathFromFileURL($t->{url});
		next if !defined $path || $path eq '';
		my $dir = dirname($path);
		if (defined $dir && $dir ne '' && !$seen_dir{$dir}++) {
			push @all_dirs, $dir;
		}
	}

	if (!@all_dirs) {
		return { ok => 0, error => 'Could not determine album folder path on disk.' };
	}

	my $all_disc_dirs   = $prefs->get('all_disc_dirs');
	$all_disc_dirs      = 1 if !defined $all_disc_dirs;
	my $backup_existing = $prefs->get('backup_existing');
	$backup_existing    = 1 if !defined $backup_existing;
	my $base_name       = sanitize_base_filename($prefs->get('cover_filename'));
	my $ext             = lc($info->{ext});
	my $target_filename = "$base_name.$ext";

	my @target_dirs = $all_disc_dirs ? @all_dirs : ($all_dirs[0]);

	# Pre-flight writability check on all target directories before modifying anything
	for my $dir (@target_dirs) {
		if (!-d $dir) {
			return { ok => 0, error => "Album directory does not exist: $dir" };
		}
		if (!-w $dir) {
			return { ok => 0, error => "Album directory is not writable by Lyrion Music Server: $dir" };
		}
	}

	my (@saved_paths, @backups, %saved_by_dir);
	my $existing_cover = $args{existing_cover_path} // '';

	for my $dir (@target_dirs) {
		my $dest_path = File::Spec->catfile($dir, $target_filename);

		# Handle existing cover files with the same base name (any image extension)
		# plus the previously detected broken/small cover file if it lives in this dir.
		my @to_handle = _find_conflicting_covers($dir, $base_name, $existing_cover);
		for my $old_path (@to_handle) {
			next if !-f $old_path;
			if ($backup_existing) {
				my $bak = _backup_file($old_path);
				push @backups, $bak if defined $bak;
			} elsif ($old_path ne $dest_path) {
				# Remove conflicting cover with a different extension (e.g. old cover.png vs new cover.jpg)
				unlink $old_path or $log->warn("Could not remove old cover $old_path: $!");
			}
		}

		my $write_err = _atomic_write($dest_path, $bytes_ref);
		if (defined $write_err) {
			return { ok => 0, error => "Failed to save cover to $dest_path: $write_err" };
		}

		push @saved_paths, $dest_path;
		$saved_by_dir{$dir} = $dest_path;
		$log->info("Saved replacement cover art ($info->{width}x$info->{height} $info->{format}) to $dest_path");
	}

	my $primary_path = $saved_paths[0];

	# Immediately update LMS database and clear stale artwork cache thumbnails
	my ($new_cover_id, $db_err) = _update_lms_database($album_id, $tracks, \%saved_by_dir, $primary_path);
	if (defined $db_err) {
		$log->warn("Saved cover to disk ($primary_path) but LMS DB update had an issue: $db_err");
	}

	return {
		ok           => 1,
		saved_paths  => \@saved_paths,
		primary_path => $primary_path,
		cover_id     => $new_cover_id // '',
		backups      => \@backups,
		width        => $info->{width},
		height       => $info->{height},
		format       => $info->{format},
		file_size    => length($$bytes_ref),
		db_warning   => $db_err,
	};
}

sub _find_conflicting_covers {
	my ($dir, $base_name, $existing_cover) = @_;
	my %found;

	if (opendir(my $dh, $dir)) {
		my @entries = readdir($dh);
		closedir($dh);

		my $base_lc = lc($base_name);
		my %ext_ok  = map { $_ => 1 } @IMAGE_EXTS;

		for my $entry (@entries) {
			next if $entry =~ /^\./;
			if ($entry =~ /^(.+)\.([a-z0-9]+)$/i) {
				my ($b, $e) = (lc($1), lc($2));
				if ($b eq $base_lc && $ext_ok{$e}) {
					my $full = File::Spec->catfile($dir, $entry);
					$found{$full} = 1 if -f $full;
				}
			}
		}
	}

	if (defined $existing_cover && $existing_cover ne '' && -f $existing_cover) {
		if (dirname($existing_cover) eq $dir) {
			$found{$existing_cover} = 1;
		}
	}

	return sort keys %found;
}

sub _backup_file {
	my ($path) = @_;
	my $bak = "$path.bak";
	my $n = 1;
	while (-e $bak && $n <= 99) {
		$bak = "$path.bak.$n";
		$n++;
	}
	if (rename($path, $bak)) {
		return $bak;
	}
	$log->warn("Could not rename $path to $bak: $!");
	return undef;
}

sub _atomic_write {
	my ($dest_path, $bytes_ref) = @_;
	my $dir = dirname($dest_path);
	my $tmp = File::Spec->catfile($dir, sprintf('.coverartfixer_tmp_%d_%d', $$, int(time() * 1000)));

	my $fh;
	if (!open $fh, '>:raw', $tmp) {
		return "cannot create temporary file: $!";
	}

	my $len = length($$bytes_ref);
	my $written = syswrite($fh, $$bytes_ref, $len);
	my $close_ok = close($fh);

	if (!defined $written || $written != $len || !$close_ok) {
		unlink $tmp;
		return "short write ($written of $len bytes)";
	}

	chmod 0644, $tmp;

	if (!rename($tmp, $dest_path)) {
		my $err = $!;
		unlink $tmp;
		return "rename failed: $err";
	}

	return undef;
}

sub _fetch_album_tracks {
	my ($album_id) = @_;
	my $dbh = Slim::Schema->dbh;
	my $sth = $dbh->prepare(q{
		SELECT id, url, cover, coverid
		FROM tracks
		WHERE album = ? AND audio = 1 AND url LIKE 'file://%'
		ORDER BY disc, tracknum, id
	});
	$sth->execute($album_id);

	my @tracks;
	while (my $row = $sth->fetchrow_hashref) {
		push @tracks, { %$row };
	}
	$sth->finish();
	return \@tracks;
}

# Update tracks.cover, tracks.coverid, tracks.cover_cached, albums.artwork,
# and clear stale entries from LMS's ArtworkCache.
sub _update_lms_database {
	my ($album_id, $tracks, $saved_by_dir, $primary_path) = @_;

	my $primary_cover_id;
	my %old_cover_ids;

	my $err;
	eval {
		my $dbh = Slim::Schema->dbh;

		# Grab current album artwork ID before updating so we can purge stale cache entries
		my ($old_album_art) = $dbh->selectrow_array(
			'SELECT artwork FROM albums WHERE id = ?', undef, $album_id
		);
		$old_cover_ids{$old_album_art} = 1 if defined $old_album_art && $old_album_art ne '';

		my $update_track = $dbh->prepare(
			'UPDATE tracks SET cover = ?, coverid = ?, cover_cached = NULL WHERE id = ?'
		);

		my %cover_id_cache;
		for my $t (@$tracks) {
			$old_cover_ids{ $t->{coverid} } = 1 if defined $t->{coverid} && $t->{coverid} ne '';

			my $track_path = Slim::Utils::Misc::pathFromFileURL($t->{url});
			my $track_dir  = defined $track_path ? dirname($track_path) : '';
			my $cover_path = $saved_by_dir->{$track_dir} || $primary_path;

			my $cid = $cover_id_cache{$cover_path};
			if (!defined $cid) {
				$cid = _generate_cover_id($cover_path, $t->{url});
				$cover_id_cache{$cover_path} = $cid;
			}

			$primary_cover_id ||= $cid if $cover_path eq $primary_path;
			$update_track->execute($cover_path, $cid, $t->{id});
		}

		$primary_cover_id ||= _generate_cover_id($primary_path, $tracks->[0]{url});

		my $update_album = $dbh->prepare('UPDATE albums SET artwork = ? WHERE id = ?');
		$update_album->execute($primary_cover_id, $album_id);

		# Commit explicitly only if AutoCommit is disabled
		if (!$dbh->{AutoCommit}) {
			$dbh->commit();
		}
	};
	if ($@) {
		$err = "$@";
	}

	# Purge stale artwork cache entries safely (works across LMS 8.x & 9.x)
	_purge_artwork_cache(keys %old_cover_ids);

	return ($primary_cover_id, $err);
}

sub _generate_cover_id {
	my ($cover_path, $track_url) = @_;
	my @st    = stat($cover_path);
	my $size  = $st[7] || 0;
	my $mtime = $st[9] || int(time());

	# Prefer LMS's own coverid generator when available
	my $cid = eval {
		if (Slim::Schema::Track->can('generateCoverId')) {
			return Slim::Schema::Track->generateCoverId({
				cover => $cover_path,
				url   => $track_url,
				size  => $size,
				mtime => $mtime,
			});
		}
		return undef;
	};

	return $cid if defined $cid && $cid ne '';

	# Deterministic 8-char hex fallback incorporating path, size, and mtime
	return substr(md5_hex(join(':', $cover_path, $size, $mtime)), 0, 8);
}

sub _purge_artwork_cache {
	my (@cover_ids) = @_;
	return if !@cover_ids;

	eval {
		require Slim::Utils::ArtworkCache;
		my $cache = Slim::Utils::ArtworkCache->new();
		return if !$cache;

		for my $cid (@cover_ids) {
			next if !defined $cid || $cid eq '';
			if ($cache->can('remove')) {
				$cache->remove($cid);
			}
		}
	};
}

1;
