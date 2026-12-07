package Plugins::CoverArtFixer::CoverSaver;

# Safely writes a selected replacement cover image into the album's folder(s)
# or into Lyrion Music Server's own writable plugin storage directory (for
# read-only music libraries), updates LMS's database and artwork cache so the
# new cover appears immediately, and reapplies LMS-stored covers after rescans.

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use File::Basename qw(dirname basename);
use File::Path qw(make_path);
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

# Return the OS username LMS is currently running under (for helpful error messages).
sub current_os_user {
	my $name = eval { scalar getpwuid($>) };
	return (defined $name && $name ne '') ? $name : "uid $>";
}

# Sanitize the configured cover base filename (without extension).
sub sanitize_base_filename {
	my ($name) = @_;
	$name = 'cover' if !defined $name;
	$name =~ s/^\s+|\s+$//g;
	$name = basename($name);
	$name =~ s/\.(?:jpe?g|png|gif|webp|bmp)$//i;
	$name =~ s/[^A-Za-z0-9._-]+/_/g;
	$name =~ s/^\.+|\.+$//g;
	return ($name ne '') ? $name : 'cover';
}

# Normalize storage_mode preference ('auto', 'album_folder', 'plugin_storage').
sub normalize_storage_mode {
	my ($mode) = @_;
	return 'album_folder'   if defined $mode && $mode eq 'album_folder';
	return 'plugin_storage' if defined $mode && $mode eq 'plugin_storage';
	return 'auto';
}

# Directory inside LMS's writable prefs directory for read-only library covers.
sub get_plugin_storage_dir {
	my $base = eval {
		require Slim::Utils::OSDetect;
		Slim::Utils::OSDetect::dirsFor('prefs');
	};
	if (!defined $base || $base eq '') {
		$base = eval { Slim::Utils::Prefs::dir() };
	}
	if (!defined $base || $base eq '') {
		$base = File::Spec->tmpdir();
	}
	return File::Spec->catdir($base, 'plugin', 'CoverArtFixer', 'covers');
}

# Look up whether any of an album's directories has a cover stored in LMS plugin storage.
sub get_stored_cover_for_dirs {
	my ($dirs) = @_;
	return undef if ref($dirs) ne 'ARRAY' || !@$dirs;

	my $map = $prefs->get('stored_covers');
	return undef if ref($map) ne 'HASH';

	for my $dir (@$dirs) {
		next if !defined $dir || $dir eq '';
		my $entry = $map->{$dir};
		next if ref($entry) ne 'HASH' || !defined $entry->{cover_path};
		return $entry->{cover_path} if -f $entry->{cover_path};
	}

	return undef;
}

# Count how many distinct cover files are currently stored in LMS plugin storage.
sub count_stored_covers {
	my $map = $prefs->get('stored_covers');
	return 0 if ref($map) ne 'HASH';
	my %unique_files;
	for my $entry (values %$map) {
		next if ref($entry) ne 'HASH' || !defined $entry->{cover_path};
		$unique_files{ $entry->{cover_path} } = 1 if -f $entry->{cover_path};
	}
	return scalar keys %unique_files;
}

# Save replacement cover art bytes for an album and update LMS DB + artwork cache.
# Parameters:
#   album_id            => numeric album ID in LMS
#   bytes_ref           => scalar ref to validated image bytes
#   image_info          => hashref from ImageInspector::inspect_bytes
#   existing_cover_path => optional path of previous cover file (for backup/cleanup)
#   storage_mode        => optional override ('auto' | 'album_folder' | 'plugin_storage')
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

	my $storage_mode = normalize_storage_mode($args{storage_mode} // $prefs->get('storage_mode'));
	my $all_disc_dirs = $prefs->get('all_disc_dirs');
	$all_disc_dirs    = 1 if !defined $all_disc_dirs;

	my @target_dirs = $all_disc_dirs ? @all_dirs : ($all_dirs[0]);

	# Check whether target album folders are writable
	my $unwritable_dir;
	for my $dir (@target_dirs) {
		if (!-d $dir || !-w $dir) {
			$unwritable_dir = $dir;
			last;
		}
	}

	my $use_plugin_storage = 0;
	my $fallback_used      = 0;

	if ($storage_mode eq 'plugin_storage') {
		$use_plugin_storage = 1;
	} elsif (defined $unwritable_dir) {
		if ($storage_mode eq 'auto') {
			$use_plugin_storage = 1;
			$fallback_used      = 1;
			$log->info("Album folder not writable ($unwritable_dir); falling back to LMS plugin storage");
		} else {
			my $user = current_os_user();
			return {
				ok    => 0,
				error => "Album directory is not writable by Lyrion Music Server (running as '$user'): $unwritable_dir. "
					. "Grant write permission or switch Storage Mode to 'Auto' or 'LMS storage' in Cover Art Fixer settings.",
			};
		}
	}

	my $ext = lc($info->{ext});
	my (@saved_paths, @backups, %saved_by_dir, $primary_path);

	if ($use_plugin_storage) {
		my $res = _save_to_plugin_storage(\@all_dirs, $album_id, $bytes_ref, $ext, $info);
		return $res if !$res->{ok};
		$primary_path = $res->{primary_path};
		@saved_paths  = ($primary_path);
		for my $d (@all_dirs) {
			$saved_by_dir{$d} = $primary_path;
		}
	} else {
		my $backup_existing = $prefs->get('backup_existing');
		$backup_existing    = 1 if !defined $backup_existing;
		my $base_name       = sanitize_base_filename($prefs->get('cover_filename'));
		my $target_filename = "$base_name.$ext";
		my $existing_cover  = $args{existing_cover_path} // '';

		for my $dir (@target_dirs) {
			my $dest_path = File::Spec->catfile($dir, $target_filename);

			my @to_handle = _find_conflicting_covers($dir, $base_name, $existing_cover);
			for my $old_path (@to_handle) {
				next if !-f $old_path;
				if ($backup_existing) {
					my $bak = _backup_file($old_path);
					push @backups, $bak if defined $bak;
				} elsif ($old_path ne $dest_path) {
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

		$primary_path = $saved_paths[0];

		# Remove any previous read-only plugin storage entries for this album's directories
		_clear_stored_covers_for_dirs(\@all_dirs);
	}

	# Immediately update LMS database and clear stale artwork cache thumbnails
	my ($new_cover_id, $db_err) = _update_lms_database($album_id, $tracks, \%saved_by_dir, $primary_path);
	if (defined $db_err) {
		$log->warn("Saved cover ($primary_path) but LMS DB update had an issue: $db_err");
	}

	return {
		ok            => 1,
		saved_paths   => \@saved_paths,
		primary_path  => $primary_path,
		storage_used  => $use_plugin_storage ? 'plugin_storage' : 'album_folder',
		fallback_used => $fallback_used ? 1 : 0,
		cover_id      => $new_cover_id // '',
		backups       => \@backups,
		width         => $info->{width},
		height        => $info->{height},
		format        => $info->{format},
		file_size     => length($$bytes_ref),
		db_warning    => $db_err,
	};
}

# Save a cover image into LMS's writable prefs/plugin/CoverArtFixer/covers directory
# and record the directory -> cover_path mapping so it survives full rescans.
sub _save_to_plugin_storage {
	my ($all_dirs, $album_id, $bytes_ref, $ext, $info) = @_;

	my $storage_dir = get_plugin_storage_dir();
	if (!-d $storage_dir) {
		eval { make_path($storage_dir) };
		if ($@ || !-d $storage_dir) {
			return { ok => 0, error => "Could not create LMS cover storage directory $storage_dir: $@" };
		}
	}

	if (!-w $storage_dir) {
		my $user = current_os_user();
		return { ok => 0, error => "LMS cover storage directory is not writable by '$user': $storage_dir" };
	}

	# Stable filename derived from sorted album directories so replacing the same
	# album overwrites cleanly without accumulating orphan files.
	my $key_hash  = substr(md5_hex(join("\n", sort @$all_dirs)), 0, 16);
	my $dest_path = File::Spec->catfile($storage_dir, "cover_${key_hash}.$ext");

	# Remove any prior stored file for this album with a different extension
	my $map = $prefs->get('stored_covers');
	$map = (ref($map) eq 'HASH') ? { %$map } : {};
	for my $dir (@$all_dirs) {
		my $old = $map->{$dir};
		if (ref($old) eq 'HASH' && defined $old->{cover_path} && $old->{cover_path} ne $dest_path && -f $old->{cover_path}) {
			unlink $old->{cover_path};
		}
	}

	my $write_err = _atomic_write($dest_path, $bytes_ref);
	if (defined $write_err) {
		return { ok => 0, error => "Failed to save cover to LMS storage ($dest_path): $write_err" };
	}

	my $now = int(time());
	for my $dir (@$all_dirs) {
		$map->{$dir} = {
			cover_path => $dest_path,
			album_id   => int($album_id),
			saved_at   => $now,
		};
	}
	$prefs->set('stored_covers', $map);

	$log->info("Saved replacement cover art ($info->{width}x$info->{height} $info->{format}) to LMS storage: $dest_path");

	return {
		ok           => 1,
		primary_path => $dest_path,
	};
}

sub _clear_stored_covers_for_dirs {
	my ($dirs) = @_;
	my $map = $prefs->get('stored_covers');
	return if ref($map) ne 'HASH' || !%$map;

	my %copy = %$map;
	my $changed = 0;
	my %removed_files;

	for my $dir (@$dirs) {
		if (exists $copy{$dir}) {
			my $entry = delete $copy{$dir};
			$removed_files{ $entry->{cover_path} } = 1
				if ref($entry) eq 'HASH' && defined $entry->{cover_path};
			$changed = 1;
		}
	}

	return if !$changed;
	$prefs->set('stored_covers', \%copy);

	# Unlink stored files no longer referenced by any remaining directory
	my %still_used = map { ($_->{cover_path} // '') => 1 } grep { ref($_) eq 'HASH' } values %copy;
	for my $f (keys %removed_files) {
		unlink $f if !$still_used{$f} && -f $f;
	}
}

# Re-apply all covers stored in LMS plugin storage after a library rescan.
# Matches albums by track directory path so it works even after a full
# "Clear library and rescan everything" where albums.id values change.
sub reapply_stored_covers {
	my $map = $prefs->get('stored_covers');
	return { applied_albums => 0, applied_tracks => 0 }
		if ref($map) ne 'HASH' || !%$map;

	# Keep only entries whose stored cover file still exists on disk
	my %active_by_dir;
	for my $dir (keys %$map) {
		my $entry = $map->{$dir};
		next if ref($entry) ne 'HASH' || !defined $entry->{cover_path};
		next if !-f $entry->{cover_path};
		$active_by_dir{$dir} = $entry->{cover_path};
	}

	return { applied_albums => 0, applied_tracks => 0 } if !%active_by_dir;

	my $applied_albums = 0;
	my $applied_tracks = 0;

	eval {
		my $dbh = Slim::Schema->dbh;
		my $sth = $dbh->prepare(q{
			SELECT id, album, url, cover, coverid
			FROM tracks
			WHERE audio = 1 AND url LIKE 'file://%'
		});
		$sth->execute();

		my %tracks_by_album;
		my %saved_by_album_dir;
		while (my $row = $sth->fetchrow_hashref) {
			my $path = Slim::Utils::Misc::pathFromFileURL($row->{url});
			next if !defined $path || $path eq '';
			my $dir = dirname($path);
			my $cover_path = $active_by_dir{$dir};
			next if !defined $cover_path;

			my $aid = $row->{album};
			next if !defined $aid;
			push @{ $tracks_by_album{$aid} }, { %$row };
			$saved_by_album_dir{$aid}{$dir} = $cover_path;
		}
		$sth->finish();

		for my $aid (keys %tracks_by_album) {
			my $tracks = $tracks_by_album{$aid};
			my $dir_map = $saved_by_album_dir{$aid};
			my ($primary_path) = values %$dir_map;
			my ($cid, $err) = _update_lms_database($aid, $tracks, $dir_map, $primary_path);
			if (!defined $err) {
				$applied_albums++;
				$applied_tracks += scalar(@$tracks);
			} else {
				$log->warn("Failed to reapply stored cover for album $aid: $err");
			}
		}
	};

	if ($@) {
		$log->warn("reapply_stored_covers error: $@");
	} elsif ($applied_albums > 0) {
		$log->info("Re-applied LMS-stored covers to $applied_albums album(s) ($applied_tracks track(s))");
	}

	return {
		applied_albums => $applied_albums,
		applied_tracks => $applied_tracks,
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

		if (!$dbh->{AutoCommit}) {
			$dbh->commit();
		}
	};
	if ($@) {
		$err = "$@";
	}

	_purge_artwork_cache(keys %old_cover_ids);

	return ($primary_cover_id, $err);
}

sub _generate_cover_id {
	my ($cover_path, $track_url) = @_;
	my @st    = stat($cover_path);
	my $size  = $st[7] || 0;
	my $mtime = $st[9] || int(time());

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
