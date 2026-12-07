package Plugins::CoverArtFixer::Scanner;

# Non-blocking chunked album artwork auditor for Lyrion Music Server.
# Scans local library albums to detect missing, small, or corrupted album art
# (both standalone folder files and embedded track artwork).

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Spec;
use Time::HiRes qw(time);

use Slim::Schema;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::CoverArtFixer::CoverSaver;
use Plugins::CoverArtFixer::ImageInspector;

use constant BATCH_SIZE     => 20;
use constant BATCH_INTERVAL => 0.01; # 10ms yield between batches

my $log         = logger('plugin.coverartfixer');
my $prefs       = preferences('plugin.coverartfixer');
my $serverPrefs = preferences('server');

# Common standalone cover filenames LMS recognizes (in priority order)
my @STANDARD_COVER_BASES = qw(cover folder front album thumb artwork);
my @IMAGE_EXTS           = qw(jpg jpeg png gif webp bmp);

my $HAS_AUDIO_SCAN;

sub _has_audio_scan {
	return $HAS_AUDIO_SCAN if defined $HAS_AUDIO_SCAN;
	$HAS_AUDIO_SCAN = eval { require Audio::Scan; 1 } ? 1 : 0;
	return $HAS_AUDIO_SCAN;
}

# Scan state (single active library scan at a time)
my %state = (
	running        => 0,
	total          => 0,
	scanned        => 0,
	started_at     => 0,
	finished_at    => 0,
	min_size_used  => 500,
	queue          => [],
	albums_by_id   => {},
	album_order    => [],
	counts         => { missing => 0, small => 0, corrupted => 0, ok => 0 },
	error          => undef,
);

sub is_running {
	return $state{running} ? 1 : 0;
}

sub get_status {
	return {
		running       => $state{running} ? 1 : 0,
		total         => $state{total},
		scanned       => $state{scanned},
		started_at    => $state{started_at},
		finished_at   => $state{finished_at},
		min_size_used => $state{min_size_used},
		counts        => { %{ $state{counts} } },
		has_results   => scalar(@{ $state{album_order} }) > 0 ? 1 : 0,
		error         => $state{error},
	};
}

sub cancel_scan {
	Slim::Utils::Timers::killTimers(undef, \&_process_batch);
	$state{running} = 0;
	$state{queue}   = [];
}

# Start a new chunked library scan.
sub start_scan {
	my (%opts) = @_;
	my $force = $opts{force} ? 1 : 0;

	return get_status() if $state{running} && !$force;

	cancel_scan();

	my $min_size = $prefs->get('min_size');
	$min_size = 500 if !defined $min_size || $min_size !~ /^\d+$/ || $min_size < 16;

	my $rows = eval { _fetch_local_albums() };
	if ($@ || ref($rows) ne 'ARRAY') {
		my $err = $@ || 'Failed to query LMS library database';
		$log->error("Library scan failed: $err");
		$state{error} = "$err";
		return get_status();
	}

	%state = (
		running       => 1,
		total         => scalar(@$rows),
		scanned       => 0,
		started_at    => time(),
		finished_at   => 0,
		min_size_used => $min_size,
		queue         => $rows,
		albums_by_id  => {},
		album_order   => [],
		counts        => { missing => 0, small => 0, corrupted => 0, ok => 0 },
		error         => undef,
	);

	if ($state{total} == 0) {
		$state{running}     = 0;
		$state{finished_at} = time();
		return get_status();
	}

	$log->info("Starting album artwork audit for $state{total} local albums (min_size=${min_size}px)");
	Slim::Utils::Timers::setTimer(undef, time() + BATCH_INTERVAL, \&_process_batch);

	return get_status();
}

sub _process_batch {
	return if !$state{running};

	my $min_size = $state{min_size_used};
	my $processed = 0;

	while ($processed < BATCH_SIZE && @{ $state{queue} }) {
		my $row = shift @{ $state{queue} };
		my $record = eval { inspect_album_row($row, $min_size) };
		if ($@ || !$record) {
			$log->warn("Error inspecting album $row->{id}: $@");
			$record = {
				id             => $row->{id},
				title          => $row->{title} // 'Unknown Album',
				artist         => $row->{artist} // 'Unknown Artist',
				year           => $row->{year} || '',
				musicbrainz_id => $row->{musicbrainz_id} // '',
				artwork_id     => $row->{artwork} // '',
				status         => 'corrupted',
				source         => 'unknown',
				reason         => 'Inspection error: ' . ($@ || 'unknown error'),
				dirs           => [],
				dir            => '',
				track_count    => 0,
			};
		}

		$state{albums_by_id}{ $record->{id} } = $record;
		push @{ $state{album_order} }, $record->{id};
		my $st = $record->{status} || 'missing';
		$state{counts}{$st} = ($state{counts}{$st} || 0) + 1;
		$state{scanned}++;
		$processed++;
	}

	if (@{ $state{queue} }) {
		Slim::Utils::Timers::setTimer(undef, time() + BATCH_INTERVAL, \&_process_batch);
	} else {
		$state{running}     = 0;
		$state{finished_at} = time();
		$log->info(sprintf(
			'Artwork audit finished: %d total (%d missing, %d small, %d corrupted, %d ok)',
			$state{scanned},
			$state{counts}{missing},
			$state{counts}{small},
			$state{counts}{corrupted},
			$state{counts}{ok},
		));
	}
}

# Re-inspect a single album by ID and update cached results in place.
sub inspect_album_by_id {
	my ($album_id) = @_;
	return undef if !defined $album_id || $album_id !~ /^\d+$/;

	my $min_size = $prefs->get('min_size');
	$min_size = 500 if !defined $min_size || $min_size !~ /^\d+$/ || $min_size < 16;

	my $row = _fetch_single_album($album_id);
	return undef if !$row;

	my $record = inspect_album_row($row, $min_size);

	# Update cached state if we already have a scan table
	if (exists $state{albums_by_id}{$album_id}) {
		my $old_st = $state{albums_by_id}{$album_id}{status} || 'missing';
		$state{counts}{$old_st}-- if $state{counts}{$old_st} && $state{counts}{$old_st} > 0;
		$state{albums_by_id}{$album_id} = $record;
		my $new_st = $record->{status} || 'missing';
		$state{counts}{$new_st} = ($state{counts}{$new_st} || 0) + 1;
	} else {
		$state{albums_by_id}{$album_id} = $record;
		push @{ $state{album_order} }, $album_id;
		my $new_st = $record->{status} || 'missing';
		$state{counts}{$new_st} = ($state{counts}{$new_st} || 0) + 1;
		$state{scanned}++;
		$state{total} = $state{scanned} if $state{total} < $state{scanned};
	}

	return $record;
}

sub get_album_record {
	my ($album_id) = @_;
	return undef if !defined $album_id;
	return $state{albums_by_id}{$album_id} if exists $state{albums_by_id}{$album_id};
	return inspect_album_by_id($album_id);
}

# Quick check whether an album has local file:// tracks (used by context menu).
sub is_local_album {
	my ($album_id) = @_;
	return 0 if !defined $album_id || $album_id !~ /^\d+$/;
	my $tracks = eval { _fetch_album_tracks($album_id) };
	return (ref($tracks) eq 'ARRAY' && @$tracks > 0) ? 1 : 0;
}

# Return filtered, searched, sorted, paginated albums from the latest scan.
sub query_albums {
	my (%opts) = @_;
	my $filter = lc($opts{filter} || 'problems');
	my $search = defined $opts{search} ? lc($opts{search}) : '';
	my $sort   = lc($opts{sort}   || 'artist');
	my $start  = defined $opts{start} && $opts{start} =~ /^\d+$/ ? int($opts{start}) : 0;
	my $limit  = defined $opts{limit} && $opts{limit} =~ /^\d+$/ ? int($opts{limit}) : 60;
	$limit = 200 if $limit > 200;
	$limit = 1   if $limit < 1;

	$search =~ s/^\s+|\s+$//g;

	my @matched;
	for my $id (@{ $state{album_order} }) {
		my $rec = $state{albums_by_id}{$id} || next;
		my $st  = $rec->{status} || 'missing';

		if ($filter eq 'problems') {
			next if $st eq 'ok';
		} elsif ($filter ne 'all') {
			next if $st ne $filter;
		}

		if ($search ne '') {
			my $hay = lc(join(' ',
				$rec->{artist} // '',
				$rec->{title}  // '',
				$rec->{dir}    // '',
				$rec->{reason} // '',
			));
			next if index($hay, $search) < 0;
		}

		push @matched, $rec;
	}

	my %status_rank = (corrupted => 0, missing => 1, small => 2, ok => 3);
	if ($sort eq 'album') {
		@matched = sort { lc($a->{title} // '') cmp lc($b->{title} // '') || lc($a->{artist} // '') cmp lc($b->{artist} // '') } @matched;
	} elsif ($sort eq 'status') {
		@matched = sort {
			($status_rank{ $a->{status} } // 9) <=> ($status_rank{ $b->{status} } // 9)
				|| lc($a->{artist} // '') cmp lc($b->{artist} // '')
				|| lc($a->{title}  // '') cmp lc($b->{title}  // '')
		} @matched;
	} elsif ($sort eq 'size') {
		@matched = sort {
			my $sa = ($a->{width} || 0) * ($a->{height} || 0);
			my $sb = ($b->{width} || 0) * ($b->{height} || 0);
			$sa <=> $sb || lc($a->{artist} // '') cmp lc($b->{artist} // '')
		} @matched;
	} else {
		@matched = sort { lc($a->{artist} // '') cmp lc($b->{artist} // '') || lc($a->{title} // '') cmp lc($b->{title} // '') } @matched;
	}

	my $total_matched = scalar(@matched);
	my @page;
	if ($start < $total_matched) {
		my $end = $start + $limit - 1;
		$end = $total_matched - 1 if $end >= $total_matched;
		@page = @matched[$start .. $end];
	}

	return {
		albums        => \@page,
		total_matched => $total_matched,
		start         => $start,
		limit         => $limit,
		status        => get_status(),
	};
}

# Database queries
sub _fetch_local_albums {
	my $dbh = Slim::Schema->dbh;
	my $sth = $dbh->prepare(q{
		SELECT a.id, a.title, a.year, a.artwork, a.musicbrainz_id,
		       COALESCE(c.name, '') AS artist
		FROM albums a
		LEFT JOIN contributors c ON c.id = a.contributor
		WHERE EXISTS (
			SELECT 1 FROM tracks t
			WHERE t.album = a.id AND t.audio = 1 AND t.url LIKE 'file://%'
		)
		ORDER BY LOWER(COALESCE(c.name, '')), LOWER(COALESCE(a.title, '')), a.id
	});
	$sth->execute();

	my @rows;
	while (my $row = $sth->fetchrow_hashref) {
		push @rows, { %$row };
	}
	$sth->finish();
	return \@rows;
}

sub _fetch_single_album {
	my ($album_id) = @_;
	my $dbh = Slim::Schema->dbh;
	my $sth = $dbh->prepare(q{
		SELECT a.id, a.title, a.year, a.artwork, a.musicbrainz_id,
		       COALESCE(c.name, '') AS artist
		FROM albums a
		LEFT JOIN contributors c ON c.id = a.contributor
		WHERE a.id = ?
	});
	$sth->execute($album_id);
	my $row = $sth->fetchrow_hashref;
	$sth->finish();
	return $row ? { %$row } : undef;
}

sub _fetch_album_tracks {
	my ($album_id) = @_;
	my $dbh = Slim::Schema->dbh;
	my $sth = $dbh->prepare_cached(q{
		SELECT id, url, cover, coverid
		FROM tracks
		WHERE album = ? AND audio = 1 AND url LIKE 'file://%'
		ORDER BY disc, tracknum, id
	});
	$sth->execute($album_id);

	my @tracks;
	while (my $t = $sth->fetchrow_hashref) {
		push @tracks, { %$t };
	}
	$sth->finish();
	return \@tracks;
}

# Inspect an album row and classify its current cover artwork.
sub inspect_album_row {
	my ($row, $min_size) = @_;
	$min_size ||= 500;

	my $tracks = _fetch_album_tracks($row->{id});

	my (@dirs, %seen_dir);
	my ($db_cover_file, $embedded_track_path, $has_embedded_flag, $first_track_path, $first_coverid);

	for my $t (@$tracks) {
		my $path = Slim::Utils::Misc::pathFromFileURL($t->{url});
		next if !defined $path || $path eq '';

		$first_track_path ||= $path;
		$first_coverid    ||= $t->{coverid} if defined $t->{coverid} && $t->{coverid} ne '';

		my $dir = dirname($path);
		if (defined $dir && $dir ne '' && !$seen_dir{$dir}++) {
			push @dirs, $dir;
		}

		my $c = $t->{cover};
		if (defined $c && $c ne '' && $c ne '0') {
			if ($c =~ /^\d+$/) {
				$has_embedded_flag = 1;
				$embedded_track_path ||= $path;
			} else {
				$db_cover_file ||= $c;
			}
		}
	}

	my $artwork_id = (defined $row->{artwork} && $row->{artwork} ne '' && $row->{artwork} ne '0')
		? $row->{artwork}
		: ($first_coverid // '');

	my $base_record = {
		id             => int($row->{id}),
		title          => $row->{title}          // 'Unknown Album',
		artist         => $row->{artist}         || 'Various Artists',
		year           => $row->{year}           ? int($row->{year}) : '',
		musicbrainz_id => $row->{musicbrainz_id} // '',
		artwork_id     => $artwork_id,
		track_count    => scalar(@$tracks),
		dirs           => \@dirs,
		dir            => $dirs[0] // '',
		cover_path     => '',
		width          => undef,
		height         => undef,
		format         => undef,
		file_size      => 0,
	};

	# 0. Cover saved in LMS plugin storage (read-only library mode)
	my $stored_cover = Plugins::CoverArtFixer::CoverSaver::get_stored_cover_for_dirs(\@dirs);
	if (defined $stored_cover && -f $stored_cover) {
		my $info = Plugins::CoverArtFixer::ImageInspector::inspect_file(
			$stored_cover,
			min_size   => $min_size,
			deep_check => 1,
		);
		return _merge_inspection($base_record, $info, 'lms_storage', $stored_cover);
	}

	# 1. Standalone cover path recorded in LMS tracks.cover
	if (defined $db_cover_file && -e $db_cover_file) {
		my $info = Plugins::CoverArtFixer::ImageInspector::inspect_file(
			$db_cover_file,
			min_size   => $min_size,
			deep_check => 1,
		);
		my $storage_dir = Plugins::CoverArtFixer::CoverSaver::get_plugin_storage_dir();
		my $src = (index($db_cover_file, $storage_dir) == 0) ? 'lms_storage' : 'file';
		return _merge_inspection($base_record, $info, $src, $db_cover_file);
	}

	# 2. Standalone cover image on disk inside the album folder(s)
	my $disk_cover = find_standalone_cover_on_disk(\@dirs);
	if (defined $disk_cover) {
		my $info = Plugins::CoverArtFixer::ImageInspector::inspect_file(
			$disk_cover,
			min_size   => $min_size,
			deep_check => 1,
		);
		return _merge_inspection($base_record, $info, 'file', $disk_cover);
	}

	# 3. Embedded artwork inside audio file
	my $check_audio_path = $embedded_track_path || $first_track_path;
	if ($has_embedded_flag && defined $check_audio_path && -f $check_audio_path) {
		my ($bytes_ref, $extract_err) = extract_embedded_artwork($check_audio_path);
		if ($bytes_ref) {
			my $info = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(
				$bytes_ref,
				min_size   => $min_size,
				deep_check => 1,
			);
			my $merged = _merge_inspection($base_record, $info, 'embedded', '');
			if ($merged->{status} eq 'small') {
				$merged->{reason} = 'Embedded art: ' . $merged->{reason};
			} elsif ($merged->{status} eq 'corrupted') {
				$merged->{reason} = 'Embedded art: ' . $merged->{reason};
			}
			return $merged;
		} else {
			return {
				%$base_record,
				status => 'corrupted',
				source => 'embedded',
				reason => $extract_err || 'Embedded cover art could not be decoded',
			};
		}
	}

	# 4. Referenced file vanished from disk
	if (defined $db_cover_file && !-e $db_cover_file) {
		return {
			%$base_record,
			status => 'missing',
			source => 'none',
			reason => 'Referenced cover file is missing from disk',
		};
	}

	# 5. No cover art anywhere
	return {
		%$base_record,
		status => 'missing',
		source => 'none',
		reason => 'No album art found',
	};
}

sub _merge_inspection {
	my ($base, $info, $source, $cover_path) = @_;
	return {
		%$base,
		status     => $info->{status}    || 'corrupted',
		source     => $source,
		cover_path => $cover_path        // '',
		width      => $info->{width},
		height     => $info->{height},
		format     => $info->{format},
		file_size  => $info->{file_size} || 0,
		reason     => $info->{reason}    || '',
	};
}

# Look for standalone cover art files in the album directories (and common parent if multi-disc).
sub find_standalone_cover_on_disk {
	my ($dirs) = @_;
	return undef if ref($dirs) ne 'ARRAY' || !@$dirs;

	my @search_dirs = @$dirs;

	# If multi-disc (e.g. Album/Disc 1, Album/Disc 2), also check the shared parent directory
	if (scalar(@$dirs) > 1) {
		my $parent = dirname($dirs->[0]);
		my $all_share = 1;
		for my $d (@$dirs) {
			if (dirname($d) ne $parent) {
				$all_share = 0;
				last;
			}
		}
		push @search_dirs, $parent if $all_share && defined $parent && $parent ne '';
	}

	# Include LMS's configured coverArt filename if set
	my @custom_names;
	my $lms_cover_pref = eval { $serverPrefs->get('coverArt') };
	if (defined $lms_cover_pref && $lms_cover_pref ne '') {
		push @custom_names, lc($lms_cover_pref);
	}

	my %ext_ok = map { $_ => 1 } @IMAGE_EXTS;

	for my $dir (@search_dirs) {
		next if !defined $dir || !-d $dir;

		opendir(my $dh, $dir) or next;
		my @entries = grep { !/^\./ && -f File::Spec->catfile($dir, $_) } readdir($dh);
		closedir($dh);
		next if !@entries;

		my %by_lower = map { lc($_) => $_ } @entries;

		# 1. Exact match for LMS custom coverArt setting
		for my $cname (@custom_names) {
			if (exists $by_lower{$cname}) {
				return File::Spec->catfile($dir, $by_lower{$cname});
			}
		}

		# 2. Standard LMS standalone cover names in priority order
		for my $base (@STANDARD_COVER_BASES) {
			for my $ext (@IMAGE_EXTS) {
				my $cand = "$base.$ext";
				if (exists $by_lower{$cand}) {
					return File::Spec->catfile($dir, $by_lower{$cand});
				}
			}
		}

		# 3. Single image file in album directory (LMS also treats a sole image in an album folder as cover)
		my @img_files = grep { /\.([a-z0-9]+)$/i && $ext_ok{ lc($1) } } sort @entries;
		if (scalar(@img_files) == 1) {
			return File::Spec->catfile($dir, $img_files[0]);
		}
	}

	return undef;
}

# Extract embedded cover art bytes from an audio file using Audio::Scan (bundled in LMS).
sub extract_embedded_artwork {
	my ($audio_path) = @_;
	return (undef, 'Audio file not found') if !defined $audio_path || !-f $audio_path;

	if (_has_audio_scan()) {
		my $scan = eval {
			local $ENV{AUDIO_SCAN_NO_ARTWORK} = 0;
			Audio::Scan->scan($audio_path);
		};
		if ($scan && ref($scan->{tags}) eq 'HASH') {
			my $tags = $scan->{tags};
			my $blob = _extract_blob_from_tags($tags);
			return (\$blob, undef) if defined $blob && length($blob) > 0;
		}
	}

	# Fallback: Slim::Formats::readTags / Slim::Music::Artwork if available
	my $slim_blob = eval {
		require Slim::Music::Artwork;
		if (Slim::Music::Artwork->can('readCoverTag')) {
			return Slim::Music::Artwork::readCoverTag($audio_path);
		}
		return undef;
	};
	if (defined $slim_blob) {
		my $raw = ref($slim_blob) eq 'SCALAR' ? $$slim_blob : $slim_blob;
		return (\$raw, undef) if defined $raw && length($raw) > 0;
	}

	return (undef, 'Embedded cover art could not be read from audio file');
}

sub _extract_blob_from_tags {
	my ($tags) = @_;

	# FLAC / Ogg Vorbis / Opus: ALLPICTURES => [ { image_data => ... }, ... ]
	if (ref($tags->{ALLPICTURES}) eq 'ARRAY' && @{ $tags->{ALLPICTURES} }) {
		# Prefer Front Cover (picture_type == 3)
		for my $pic (@{ $tags->{ALLPICTURES} }) {
			next if ref($pic) ne 'HASH';
			if (($pic->{picture_type} // -1) == 3 && defined $pic->{image_data} && length($pic->{image_data}) > 0) {
				return $pic->{image_data};
			}
		}
		for my $pic (@{ $tags->{ALLPICTURES} }) {
			next if ref($pic) ne 'HASH';
			return $pic->{image_data} if defined $pic->{image_data} && length($pic->{image_data}) > 0;
		}
	}

	# MP3 ID3v2 APIC: [ mime, type, desc, image_data ] or array of those
	if (exists $tags->{APIC}) {
		my $apic = $tags->{APIC};
		if (ref($apic) eq 'ARRAY') {
			if (ref($apic->[0]) eq 'ARRAY') {
				for my $frame (@$apic) {
					return $frame->[3] if ($frame->[1] // -1) == 3 && defined $frame->[3] && length($frame->[3]) > 0;
				}
				return $apic->[0][3] if defined $apic->[0][3] && length($apic->[0][3]) > 0;
			} elsif (defined $apic->[3] && !ref($apic->[3]) && length($apic->[3]) > 0) {
				return $apic->[3];
			}
		}
	}

	# MP4 / M4A: COVR (raw bytes or arrayref of raw bytes)
	if (exists $tags->{COVR}) {
		my $covr = $tags->{COVR};
		if (ref($covr) eq 'ARRAY' && defined $covr->[0] && length($covr->[0]) > 0) {
			return $covr->[0];
		} elsif (!ref($covr) && defined $covr && length($covr) > 0) {
			return $covr;
		}
	}

	# WMA / ASF: WM/Picture => { image => ... } or arrayref
	if (exists $tags->{'WM/Picture'}) {
		my $wmp = $tags->{'WM/Picture'};
		my @list = ref($wmp) eq 'ARRAY' ? @$wmp : ($wmp);
		for my $p (@list) {
			next if ref($p) ne 'HASH';
			return $p->{image} if defined $p->{image} && length($p->{image}) > 0;
		}
	}

	return undef;
}

1;
