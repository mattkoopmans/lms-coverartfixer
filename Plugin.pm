package Plugins::CoverArtFixer::Plugin;

# Lyrion Music Server plugin: Cover Art Fixer
# Audits local albums for missing, small, or corrupted cover art, searches
# MusicBrainz and the Cover Art Archive for replacements, and saves the
# selected cover directly against the album (in the album folder or in LMS's
# writable plugin storage for read-only music libraries).

use strict;
use warnings;

use base qw(Slim::Plugin::Base);

use Scalar::Util qw(blessed);
use Time::HiRes qw(time);

use Slim::Control::Request;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Timers;

use Plugins::CoverArtFixer::CoverSaver;
use Plugins::CoverArtFixer::MusicBrainz;
use Plugins::CoverArtFixer::Scanner;

use constant PLUGIN_VERSION => '0.2';

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.coverartfixer',
	'defaultLevel' => 'WARN',
	'description'  => 'PLUGIN_COVER_ART_FIXER',
});

my $prefs = preferences('plugin.coverartfixer');

sub initPlugin {
	my $class = shift;

	$prefs->init({
		min_size        => 500,
		cover_filename  => 'cover',
		backup_existing => 1,
		all_disc_dirs   => 1,
		prefer_size     => 'full',
		storage_mode    => 'auto',
		stored_covers   => {},
	});

	$class->SUPER::initPlugin(@_);

	if (main::WEBUI) {
		require Plugins::CoverArtFixer::Settings;
		Plugins::CoverArtFixer::Settings->new();

		require Slim::Web::Pages;
		Slim::Web::Pages->addPageFunction(
			qr{^plugins/CoverArtFixer/index\.html},
			\&handleWebIndex,
		);

		if (Slim::Web::Pages->can('addPageLinks')) {
			Slim::Web::Pages->addPageLinks('plugins', {
				'PLUGIN_COVER_ART_FIXER' => 'plugins/CoverArtFixer/index.html',
			});
		}
	}

	# Add "Find / Replace Cover Art" to every local album's context menu
	eval {
		require Slim::Menu::AlbumInfo;
		Slim::Menu::AlbumInfo->registerInfoProvider(
			coverartfixer => (
				after => 'middle',
				func  => \&albumInfoHandler,
			)
		);
	};
	if ($@) {
		$log->warn("Could not register AlbumInfo context menu provider: $@");
	}

	# Re-apply LMS-stored covers automatically after library rescans finish
	Slim::Control::Request::subscribe(
		\&onRescanDone,
		[['rescan'], ['done']],
	);

	# JSON-RPC / CLI commands:
	#   coverartfixer status
	#   coverartfixer scan [force:1] [min_size:500]
	#   coverartfixer albums [filter:problems|missing|small|corrupted|ok|all] [search:...] [sort:artist|album|status|size] [start:0] [limit:60]
	#   coverartfixer inspect album_id:<id>
	#   coverartfixer search [album_id:<id>] [artist:...] [album:...] [mbid:...] [explicit:1]
	#   coverartfixer apply album_id:<id> image_url:<url> [storage_mode:auto|album_folder|plugin_storage]
	#   coverartfixer reapply
	Slim::Control::Request::addDispatch(
		['coverartfixer', 'status'],
		[0, 1, 1, \&cliStatus],
	);
	Slim::Control::Request::addDispatch(
		['coverartfixer', 'scan'],
		[0, 0, 1, \&cliScan],
	);
	Slim::Control::Request::addDispatch(
		['coverartfixer', 'albums'],
		[0, 1, 1, \&cliAlbums],
	);
	Slim::Control::Request::addDispatch(
		['coverartfixer', 'inspect'],
		[0, 0, 1, \&cliInspect],
	);
	Slim::Control::Request::addDispatch(
		['coverartfixer', 'search'],
		[0, 1, 1, \&cliSearch],
	);
	Slim::Control::Request::addDispatch(
		['coverartfixer', 'apply'],
		[0, 0, 1, \&cliApply],
	);
	Slim::Control::Request::addDispatch(
		['coverartfixer', 'reapply'],
		[0, 0, 1, \&cliReapply],
	);

	$log->info('Cover Art Fixer ' . PLUGIN_VERSION . ' initialized');
	return;
}

sub shutdownPlugin {
	Plugins::CoverArtFixer::Scanner::cancel_scan();
	Slim::Utils::Timers::killTimers(undef, \&_delayedReapplyStoredCovers);
	eval { Slim::Control::Request::unsubscribe(\&onRescanDone) };
}

sub getDisplayName {
	return 'PLUGIN_COVER_ART_FIXER';
}

# Re-attach any covers saved in LMS plugin storage after a library rescan finishes.
sub onRescanDone {
	return if Plugins::CoverArtFixer::CoverSaver::count_stored_covers() == 0;
	Slim::Utils::Timers::killTimers(undef, \&_delayedReapplyStoredCovers);
	Slim::Utils::Timers::setTimer(undef, time() + 1.0, \&_delayedReapplyStoredCovers);
}

sub _delayedReapplyStoredCovers {
	Plugins::CoverArtFixer::CoverSaver::reapply_stored_covers();
}

# ---------------------------------------------------------------------------
# Album context menu ("Find / Replace Cover Art")
# ---------------------------------------------------------------------------
sub _localized {
	my ($client, $token) = @_;
	return $client ? cstring($client, $token) : string($token);
}

sub _build_webui_album_url {
	my ($album_id) = @_;
	my $base = eval {
		require Slim::Utils::Network;
		Slim::Utils::Network::serverURL();
	};
	$base //= '';
	$base =~ s{/$}{};
	return "$base/plugins/CoverArtFixer/index.html?album_id=$album_id";
}

sub albumInfoHandler {
	my ($client, $url, $album, $remoteMeta, $tags, $filter) = @_;

	return undef unless $album && blessed($album) && $album->can('id');
	my $album_id = $album->id;
	return undef unless defined $album_id && $album_id =~ /^\d+$/;

	# Only offer Cover Art Fixer on local library albums
	return undef unless Plugins::CoverArtFixer::Scanner::is_local_album($album_id);

	my $album_name  = ($album->can('title') ? $album->title : undef)
		|| ($album->can('name') ? $album->name : '')
		|| '';
	my $artist_name = '';
	my $mbid        = ($album->can('musicbrainz_id') ? $album->musicbrainz_id : '') || '';

	if ($album->can('contributor')) {
		my $contrib = $album->contributor;
		$artist_name = $contrib->name if $contrib && blessed($contrib) && $contrib->can('name');
	}

	return {
		type        => 'link',
		name        => _localized($client, 'PLUGIN_COVER_ART_FIXER_FIND_ALBUM_ART'),
		url         => \&_albumArtMenuCallback,
		passthrough => [ {
			album_id => int($album_id),
			artist   => $artist_name,
			album    => $album_name,
			mbid     => $mbid,
		} ],
		favorites   => 0,
	};
}

sub _albumArtMenuCallback {
	my ($client, $cb, $args, $pt) = @_;
	$pt ||= {};

	my $album_id = $pt->{album_id};
	if (!defined $album_id || $album_id !~ /^\d+$/) {
		$cb->({ items => [ { name => 'Invalid album selection.', type => 'text' } ] });
		return;
	}

	my $rec = Plugins::CoverArtFixer::Scanner::inspect_album_by_id($album_id);
	my $artist = (defined $pt->{artist} && $pt->{artist} ne '') ? $pt->{artist} : ($rec ? $rec->{artist} : '');
	my $album  = (defined $pt->{album}  && $pt->{album}  ne '') ? $pt->{album}  : ($rec ? $rec->{title}  : '');
	my $mbid   = (defined $pt->{mbid}   && $pt->{mbid}   ne '') ? $pt->{mbid}   : ($rec ? $rec->{musicbrainz_id} : '');

	my $web_url = _build_webui_album_url($album_id);

	Plugins::CoverArtFixer::MusicBrainz::search_covers(
		{
			artist      => $artist // '',
			album       => $album  // '',
			mbid        => $mbid   // '',
			prefer_size => $prefs->get('prefer_size') || 'full',
		},
		sub {
			my ($res) = @_;
			my @items;

			# Direct link to open this album in the full Cover Art Fixer Web UI
			push @items, {
				name      => _localized($client, 'PLUGIN_COVER_ART_FIXER_OPEN_IN_WEBUI'),
				weblink   => $web_url,
				type      => 'link',
				favorites => 0,
			};

			# Current cover diagnostic line
			if ($rec) {
				my $status_str = ucfirst($rec->{status} || 'missing');
				my $detail     = $rec->{reason} ? " — $rec->{reason}" : '';
				push @items, {
					name => "Current cover: $status_str$detail",
					type => 'text',
				};
			}

			if ($res->{error}) {
				push @items, {
					name => $res->{error},
					type => 'text',
				};
			}

			my $cands = $res->{candidates} || [];
			if (@$cands) {
				for my $c (@$cands) {
					my @meta;
					push @meta, $c->{date}    if $c->{date};
					push @meta, $c->{country} if $c->{country};
					push @meta, $c->{format}  if $c->{format};
					my $meta_str  = @meta ? (' (' . join(', ', @meta) . ')') : '';
					my $exact_tag = $c->{is_exact_mbid} ? ' [Exact MBID]' : '';
					my $label     = ($c->{title} || $album || 'Cover') . $meta_str . $exact_tag;

					push @items, {
						name        => $label,
						image       => $c->{thumb_url},
						type        => 'link',
						url         => \&_applyCoverMenuCallback,
						passthrough => [ {
							album_id  => int($album_id),
							image_url => $c->{select_url} || $c->{image_url_full},
							label     => $label,
						} ],
						favorites   => 0,
					};
				}
			} elsif (!$res->{error}) {
				push @items, {
					name => _localized($client, 'PLUGIN_COVER_ART_FIXER_NO_MENU_RESULTS'),
					type => 'text',
				};
			}

			$cb->({ items => \@items });
		},
	);
}

sub _applyCoverMenuCallback {
	my ($client, $cb, $args, $pt) = @_;
	$pt ||= {};

	my $album_id  = $pt->{album_id};
	my $image_url = $pt->{image_url};

	if (!defined $album_id || $album_id !~ /^\d+$/ || !defined $image_url || $image_url eq '') {
		$cb->({ items => [ { name => 'Missing album or cover URL.', type => 'text' } ] });
		return;
	}

	my $existing_rec   = Plugins::CoverArtFixer::Scanner::get_album_record($album_id);
	my $existing_cover = $existing_rec ? ($existing_rec->{cover_path} // '') : '';

	Plugins::CoverArtFixer::MusicBrainz::download_cover(
		$image_url,
		sub {
			my ($bytes_ref, $img_info) = @_;

			my $saved = Plugins::CoverArtFixer::CoverSaver::save_cover(
				album_id            => $album_id,
				bytes_ref           => $bytes_ref,
				image_info          => $img_info,
				existing_cover_path => $existing_cover,
			);

			if (!$saved->{ok}) {
				$cb->({
					items => [ {
						name => 'Failed to save cover: ' . ($saved->{error} || 'unknown error'),
						type => 'text',
					} ],
				});
				return;
			}

			Plugins::CoverArtFixer::Scanner::inspect_album_by_id($album_id);

			my $where = ($saved->{storage_used} eq 'plugin_storage')
				? 'LMS read-only storage'
				: ($saved->{primary_path} || 'album folder');
			my $msg = sprintf(
				'Saved %dx%d %s cover to %s. Refresh the album view to see the updated artwork.',
				$saved->{width} || 0,
				$saved->{height} || 0,
				uc($saved->{format} || 'image'),
				$where,
			);

			$cb->({
				items => [ {
					name => $msg,
					type => 'text',
				} ],
			});
		},
		sub {
			my ($err) = @_;
			$cb->({
				items => [ {
					name => 'Cover download failed: ' . ($err || 'unknown error'),
					type => 'text',
				} ],
			});
		},
	);
}

# ---------------------------------------------------------------------------
# Web UI & JSON-RPC / CLI handlers
# ---------------------------------------------------------------------------
sub handleWebIndex {
	my ($client, $params) = @_;

	$params->{plugin_version}  = PLUGIN_VERSION;
	$params->{min_size}        = $prefs->get('min_size')        || 500;
	$params->{cover_filename}  = $prefs->get('cover_filename')  || 'cover';
	$params->{backup_existing} = $prefs->get('backup_existing') ? 1 : 0;
	$params->{all_disc_dirs}   = $prefs->get('all_disc_dirs')   ? 1 : 0;
	$params->{prefer_size}     = $prefs->get('prefer_size')     || 'full';
	$params->{storage_mode}    = Plugins::CoverArtFixer::CoverSaver::normalize_storage_mode($prefs->get('storage_mode'));

	return Slim::Web::HTTP::filltemplatefile('plugins/CoverArtFixer/index.html', $params);
}

sub _add_status_fields {
	my ($request, $st) = @_;
	$request->addResult('running',             $st->{running} ? 1 : 0);
	$request->addResult('total',               $st->{total}   || 0);
	$request->addResult('scanned',             $st->{scanned} || 0);
	$request->addResult('has_results',         $st->{has_results} ? 1 : 0);
	$request->addResult('min_size',            $prefs->get('min_size') || 500);
	$request->addResult('min_size_used',       $st->{min_size_used} || ($prefs->get('min_size') || 500));
	$request->addResult('cover_filename',      $prefs->get('cover_filename') || 'cover');
	$request->addResult('backup_existing',     $prefs->get('backup_existing') ? 1 : 0);
	$request->addResult('prefer_size',         $prefs->get('prefer_size') || 'full');
	$request->addResult('storage_mode',        Plugins::CoverArtFixer::CoverSaver::normalize_storage_mode($prefs->get('storage_mode')));
	$request->addResult('stored_covers_count', Plugins::CoverArtFixer::CoverSaver::count_stored_covers());
	$request->addResult('count_missing',       $st->{counts}{missing}   || 0);
	$request->addResult('count_small',         $st->{counts}{small}     || 0);
	$request->addResult('count_corrupted',     $st->{counts}{corrupted} || 0);
	$request->addResult('count_ok',            $st->{counts}{ok}        || 0);
	$request->addResult('finished_at',         $st->{finished_at}       || 0);
	$request->addResult('error',               $st->{error}) if defined $st->{error};
}

sub _add_album_to_loop {
	my ($request, $loop_name, $idx, $rec) = @_;
	$request->addResultLoop($loop_name, $idx, 'id',             $rec->{id});
	$request->addResultLoop($loop_name, $idx, 'title',          $rec->{title}          // '');
	$request->addResultLoop($loop_name, $idx, 'artist',         $rec->{artist}         // '');
	$request->addResultLoop($loop_name, $idx, 'year',           $rec->{year}           // '');
	$request->addResultLoop($loop_name, $idx, 'musicbrainz_id', $rec->{musicbrainz_id} // '');
	$request->addResultLoop($loop_name, $idx, 'artwork_id',     $rec->{artwork_id}     // '');
	$request->addResultLoop($loop_name, $idx, 'status',         $rec->{status}         // 'missing');
	$request->addResultLoop($loop_name, $idx, 'source',         $rec->{source}         // 'none');
	$request->addResultLoop($loop_name, $idx, 'reason',         $rec->{reason}         // '');
	$request->addResultLoop($loop_name, $idx, 'dir',            $rec->{dir}            // '');
	$request->addResultLoop($loop_name, $idx, 'dir_count',      ref($rec->{dirs}) eq 'ARRAY' ? scalar(@{ $rec->{dirs} }) : 0);
	$request->addResultLoop($loop_name, $idx, 'cover_path',     $rec->{cover_path}     // '');
	$request->addResultLoop($loop_name, $idx, 'track_count',    $rec->{track_count}    || 0);
	$request->addResultLoop($loop_name, $idx, 'width',          defined $rec->{width}  ? int($rec->{width})  : 0);
	$request->addResultLoop($loop_name, $idx, 'height',         defined $rec->{height} ? int($rec->{height}) : 0);
	$request->addResultLoop($loop_name, $idx, 'format',         $rec->{format}         // '');
	$request->addResultLoop($loop_name, $idx, 'file_size',      $rec->{file_size}      || 0);
}

# CLI: coverartfixer status
sub cliStatus {
	my $request = shift;
	my $st = Plugins::CoverArtFixer::Scanner::get_status();
	_add_status_fields($request, $st);
	$request->setStatusDone();
}

# CLI: coverartfixer scan [force:1] [min_size:500]
sub cliScan {
	my $request  = shift;
	my $force    = $request->getParam('force') ? 1 : 0;
	my $min_size = $request->getParam('min_size');

	if (defined $min_size && $min_size =~ /^\d+$/ && $min_size >= 64 && $min_size <= 4096) {
		$prefs->set('min_size', int($min_size));
	}

	my $st = Plugins::CoverArtFixer::Scanner::start_scan(force => $force);
	_add_status_fields($request, $st);
	$request->setStatusDone();
}

# CLI: coverartfixer albums [filter:...] [search:...] [sort:...] [start:0] [limit:60]
sub cliAlbums {
	my $request = shift;

	my $res = Plugins::CoverArtFixer::Scanner::query_albums(
		filter => $request->getParam('filter') // 'problems',
		search => $request->getParam('search') // '',
		sort   => $request->getParam('sort')   // 'artist',
		start  => $request->getParam('start')  // 0,
		limit  => $request->getParam('limit')  // 60,
	);

	_add_status_fields($request, $res->{status});
	$request->addResult('total_matched', $res->{total_matched});
	$request->addResult('start',         $res->{start});
	$request->addResult('limit',         $res->{limit});

	my $i = 0;
	for my $rec (@{ $res->{albums} }) {
		_add_album_to_loop($request, 'albums_loop', $i++, $rec);
	}
	$request->addResult('count', $i);

	$request->setStatusDone();
}

# CLI: coverartfixer inspect album_id:<id>
sub cliInspect {
	my $request  = shift;
	my $album_id = $request->getParam('album_id');

	if (!defined $album_id || $album_id !~ /^\d+$/) {
		$request->addResult('ok', 0);
		$request->addResult('error', 'Missing or invalid album_id');
		$request->setStatusDone();
		return;
	}

	my $rec = Plugins::CoverArtFixer::Scanner::inspect_album_by_id($album_id);
	if (!$rec) {
		$request->addResult('ok', 0);
		$request->addResult('error', "Album $album_id not found");
		$request->setStatusDone();
		return;
	}

	$request->addResult('ok', 1);
	_add_album_to_loop($request, 'albums_loop', 0, $rec);
	_add_status_fields($request, Plugins::CoverArtFixer::Scanner::get_status());
	$request->setStatusDone();
}

# CLI (async): coverartfixer search [album_id:<id>] [artist:...] [album:...] [mbid:...] [explicit:1]
sub cliSearch {
	my $request  = shift;
	my $album_id = $request->getParam('album_id');
	my $artist   = $request->getParam('artist');
	my $album    = $request->getParam('album');
	my $mbid     = $request->getParam('mbid');
	my $explicit = $request->getParam('explicit') ? 1 : 0;

	if (!$explicit && defined $album_id && $album_id =~ /^\d+$/) {
		my $rec = Plugins::CoverArtFixer::Scanner::get_album_record($album_id);
		if ($rec) {
			$artist = $rec->{artist}         if !defined $artist;
			$album  = $rec->{title}          if !defined $album;
			$mbid   = $rec->{musicbrainz_id} if !defined $mbid;
		}
	}

	$request->setStatusProcessing();

	Plugins::CoverArtFixer::MusicBrainz::search_covers(
		{
			artist      => $artist // '',
			album       => $album  // '',
			mbid        => $mbid   // '',
			prefer_size => $prefs->get('prefer_size') || 'full',
		},
		sub {
			my ($res) = @_;
			$request->addResult('ok',               $res->{error} ? 0 : 1);
			$request->addResult('query',            $res->{query}            // '');
			$request->addResult('releases_checked', $res->{releases_checked} || 0);
			$request->addResult('error',            $res->{error}) if defined $res->{error};

			my $cands = $res->{candidates} || [];
			my $i = 0;
			for my $c (@$cands) {
				$request->addResultLoop('candidates_loop', $i, 'caa_id',         $c->{caa_id}         // '');
				$request->addResultLoop('candidates_loop', $i, 'release_mbid',   $c->{release_mbid}   // '');
				$request->addResultLoop('candidates_loop', $i, 'title',          $c->{title}          // '');
				$request->addResultLoop('candidates_loop', $i, 'artist',         $c->{artist}         // '');
				$request->addResultLoop('candidates_loop', $i, 'date',           $c->{date}           // '');
				$request->addResultLoop('candidates_loop', $i, 'country',        $c->{country}        // '');
				$request->addResultLoop('candidates_loop', $i, 'format',         $c->{format}         // '');
				$request->addResultLoop('candidates_loop', $i, 'status',         $c->{status}         // '');
				$request->addResultLoop('candidates_loop', $i, 'types',          join(', ', @{ $c->{types} || [] }));
				$request->addResultLoop('candidates_loop', $i, 'front',          $c->{front}          ? 1 : 0);
				$request->addResultLoop('candidates_loop', $i, 'approved',       $c->{approved}       ? 1 : 0);
				$request->addResultLoop('candidates_loop', $i, 'comment',        $c->{comment}        // '');
				$request->addResultLoop('candidates_loop', $i, 'is_exact_mbid',  $c->{is_exact_mbid}  ? 1 : 0);
				$request->addResultLoop('candidates_loop', $i, 'thumb_url',      $c->{thumb_url}      // '');
				$request->addResultLoop('candidates_loop', $i, 'image_url_full', $c->{image_url_full} // '');
				$request->addResultLoop('candidates_loop', $i, 'image_url_1200', $c->{image_url_1200} // '');
				$request->addResultLoop('candidates_loop', $i, 'image_url_500',  $c->{image_url_500}  // '');
				$request->addResultLoop('candidates_loop', $i, 'select_url',     $c->{select_url}     // '');
				$i++;
			}
			$request->addResult('count', $i);
			$request->setStatusDone();
		},
	);
}

# CLI (async): coverartfixer apply album_id:<id> image_url:<url> [storage_mode:...]
sub cliApply {
	my $request      = shift;
	my $album_id     = $request->getParam('album_id');
	my $image_url    = $request->getParam('image_url');
	my $storage_mode = $request->getParam('storage_mode');

	if (!defined $album_id || $album_id !~ /^\d+$/) {
		$request->addResult('ok', 0);
		$request->addResult('error', 'Missing or invalid album_id');
		$request->setStatusDone();
		return;
	}

	if (!defined $image_url || $image_url eq '') {
		$request->addResult('ok', 0);
		$request->addResult('error', 'Missing image_url');
		$request->setStatusDone();
		return;
	}

	my $existing_rec   = Plugins::CoverArtFixer::Scanner::get_album_record($album_id);
	my $existing_cover = $existing_rec ? ($existing_rec->{cover_path} // '') : '';

	$request->setStatusProcessing();

	Plugins::CoverArtFixer::MusicBrainz::download_cover(
		$image_url,
		sub {
			my ($bytes_ref, $img_info) = @_;

			my $saved = Plugins::CoverArtFixer::CoverSaver::save_cover(
				album_id            => $album_id,
				bytes_ref           => $bytes_ref,
				image_info          => $img_info,
				existing_cover_path => $existing_cover,
				(defined $storage_mode ? (storage_mode => $storage_mode) : ()),
			);

			if (!$saved->{ok}) {
				$request->addResult('ok', 0);
				$request->addResult('error', $saved->{error} || 'Failed to save cover art');
				$request->setStatusDone();
				return;
			}

			my $updated = Plugins::CoverArtFixer::Scanner::inspect_album_by_id($album_id);

			$request->addResult('ok',            1);
			$request->addResult('saved_path',    $saved->{primary_path}  // '');
			$request->addResult('saved_count',   scalar(@{ $saved->{saved_paths} || [] }));
			$request->addResult('backup_count',  scalar(@{ $saved->{backups}     || [] }));
			$request->addResult('storage_used',  $saved->{storage_used}  // 'album_folder');
			$request->addResult('fallback_used', $saved->{fallback_used} ? 1 : 0);
			$request->addResult('cover_id',      $saved->{cover_id}      // '');
			$request->addResult('width',         $saved->{width}         || 0);
			$request->addResult('height',        $saved->{height}        || 0);
			$request->addResult('format',        $saved->{format}        // '');
			$request->addResult('file_size',     $saved->{file_size}     || 0);
			$request->addResult('db_warning',    $saved->{db_warning}) if defined $saved->{db_warning};

			if ($updated) {
				_add_album_to_loop($request, 'albums_loop', 0, $updated);
			}
			_add_status_fields($request, Plugins::CoverArtFixer::Scanner::get_status());

			$request->setStatusDone();
		},
		sub {
			my ($err) = @_;
			$request->addResult('ok', 0);
			$request->addResult('error', $err || 'Cover download failed');
			$request->setStatusDone();
		},
	);
}

# CLI: coverartfixer reapply
sub cliReapply {
	my $request = shift;
	my $res = Plugins::CoverArtFixer::CoverSaver::reapply_stored_covers();
	$request->addResult('ok',             1);
	$request->addResult('applied_albums', $res->{applied_albums} || 0);
	$request->addResult('applied_tracks', $res->{applied_tracks} || 0);
	$request->setStatusDone();
}

1;
