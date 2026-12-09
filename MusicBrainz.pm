package Plugins::CoverArtFixer::MusicBrainz;

# Asynchronous MusicBrainz WS/2 and Cover Art Archive client for Lyrion Music Server.
# Features:
#   - Queries Cover Art Archive directly first when an album already has an MBID
#     (avoiding MusicBrainz's 1 req/sec API limit entirely whenever possible).
#   - Strictly serializes MusicBrainz WS/2 requests (1 in-flight at a time, spaced
#     after completion) and caches responses in memory + via SimpleAsyncHTTP.
#   - Automatically retries HTTP 503/429/502/504 responses with exponential backoff
#     (honoring Retry-After headers when present).

use strict;
use warnings;

use Time::HiRes qw(time);
use URI::Escape qw(uri_escape_utf8);

my $decode_json_fn = eval { require JSON::XS; \&JSON::XS::decode_json }
	|| do { require JSON::PP; \&JSON::PP::decode_json };

sub _decode_json {
	return $decode_json_fn->($_[0]);
}

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Timers;

use Plugins::CoverArtFixer::ImageInspector;

use constant USER_AGENT          => 'LMS-CoverArtFixer/0.3 ( https://github.com/mattkoopmans/lms-coverartfixer )';
use constant MB_API_BASE         => 'https://musicbrainz.org/ws/2';
use constant CAA_BASE            => 'https://coverartarchive.org';
use constant MB_HTTP_TIMEOUT     => 20;
use constant CAA_HTTP_TIMEOUT    => 20;
use constant DOWNLOAD_TIMEOUT    => 35;
use constant MAX_RELEASES_FETCH  => 8;
use constant CAA_CONCURRENCY     => 2;
use constant MB_MAX_RETRIES      => 3;
use constant CAA_MAX_RETRIES     => 2;
use constant MAX_RETRY_WAIT_SECS => 15;
use constant CACHE_TTL_SECS      => 3600;
use constant CACHE_MAX_ENTRIES   => 200;

# Tunables (exposed as package vars so unit tests can run without real sleeps)
our $MB_MIN_INTERVAL   = 1.35; # seconds after completion before next MB request
our $MB_RETRY_BASE     = 2.0;  # exponential backoff base for MB 503/429/5xx
our $CAA_RETRY_BASE    = 1.5;  # exponential backoff base for CAA transient 5xx
our $RETRY_JITTER_MAX  = 0.5;

my $log = logger('plugin.coverartfixer');

# Strictly serialized queue for MusicBrainz WS/2 requests (max 1 in-flight)
my @mb_queue;
my $mb_in_flight      = 0;
my $mb_next_allowed   = 0;
my $mb_timer_set      = 0;

# Bounded in-memory TTL cache for successful MusicBrainz & CAA JSON responses
my %json_cache;

my $UUID_RE = qr/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

# Escape special Lucene query characters for MusicBrainz search.
sub escape_lucene {
	my ($str) = @_;
	return '' if !defined $str;
	$str =~ s/([+\-&|!(){}\[\]^"~*?:\\\/])/\\$1/g;
	$str =~ s/^\s+|\s+$//g;
	return $str;
}

# Clean common edition / remaster / disc suffixes so searches match on the first request.
sub clean_album_title {
	my ($title) = @_;
	return '' if !defined $title;
	my $clean = $title;
	$clean =~ s/\s*[\(\[]\s*(?:disc|cd|disk)\s*\d+(?:\s*(?:of|\/)\s*\d+)?\s*[\)\]]\s*$//i;
	$clean =~ s/\s*[\(\[]\s*(?:\d{4}\s+)?(?:remaster(?:ed)?|deluxe(?:\s+edition)?|expanded(?:\s+edition)?|special\s+edition|anniversary(?:\s+edition)?|bonus\s+track(?:s)?(?:\s+version)?|explicit|clean|mono|stereo)\s*[\)\]]\s*$//i;
	$clean =~ s/\s+-\s+(?:disc|cd)\s*\d+\s*$//i;
	$clean =~ s/^\s+|\s+$//g;
	return $clean;
}

# Normalize Cover Art Archive URLs to HTTPS to prevent browser mixed-content errors.
sub normalize_caa_url {
	my ($url) = @_;
	return '' if !defined $url || $url eq '';
	$url =~ s{^http://((?:[a-z0-9-]+\.)*(?:coverartarchive|archive)\.org/)}{https://$1}i;
	return $url;
}

# Verify a download URL belongs to Cover Art Archive / Internet Archive.
sub is_allowed_cover_url {
	my ($url) = @_;
	return 0 if !defined $url || $url eq '';
	return ($url =~ m{^https?://(?:[a-z0-9-]+\.)*(?:coverartarchive\.org|archive\.org)/[^\s]+$}i) ? 1 : 0;
}

# Build a MusicBrainz release search Lucene query.
sub build_release_query {
	my ($artist, $album, $relaxed) = @_;
	$artist //= '';
	$album  //= '';
	$artist =~ s/^\s+|\s+$//g;
	$album  =~ s/^\s+|\s+$//g;

	# Treat generic compilation artist names as no artist filter
	my $use_artist = ($artist ne '' && $artist !~ /^(?:various(?:\s+artists)?|no\s+artist|unknown(?:\s+artist)?)$/i);

	my @parts;
	if ($album ne '') {
		my $a_esc = escape_lucene($album);
		push @parts, $relaxed ? "release:($a_esc)" : qq{release:"$a_esc"};
	}
	if ($use_artist) {
		my $ar_esc = escape_lucene($artist);
		push @parts, $relaxed ? "artist:($ar_esc)" : qq{artist:"$ar_esc"};
	}
	return join(' AND ', @parts);
}

# Reset rate-limit state and in-memory cache (used by tests or shutdown).
sub reset_rate_limit {
	$mb_in_flight    = 0;
	$mb_next_allowed = 0;
	$mb_timer_set    = 0;
	@mb_queue        = ();
	%json_cache      = ();
}

sub _cache_get {
	my ($key) = @_;
	my $entry = $json_cache{$key} || return undef;
	if (time() - $entry->{ts} > CACHE_TTL_SECS) {
		delete $json_cache{$key};
		return undef;
	}
	return $entry->{data};
}

sub _cache_put {
	my ($key, $data) = @_;
	if (scalar(keys %json_cache) >= CACHE_MAX_ENTRIES) {
		my $now = time();
		for my $k (keys %json_cache) {
			delete $json_cache{$k} if $now - $json_cache{$k}{ts} > CACHE_TTL_SECS;
		}
		if (scalar(keys %json_cache) >= CACHE_MAX_ENTRIES) {
			my @oldest = sort { $json_cache{$a}{ts} <=> $json_cache{$b}{ts} } keys %json_cache;
			delete $json_cache{ $oldest[0] } if @oldest;
		}
	}
	$json_cache{$key} = { ts => time(), data => $data };
}

# Extract HTTP status code and Retry-After seconds from SimpleAsyncHTTP error callback args.
sub _extract_http_error_info {
	my ($resp, $err, $raw_resp) = @_;
	my $code = '';
	my $retry_after;

	if ($raw_resp && ref($raw_resp) && $raw_resp->can('code')) {
		$code = $raw_resp->code // '';
	}
	if (!$code && $resp && ref($resp) && $resp->can('code')) {
		$code = $resp->code // '';
	}
	if (!$code && defined $err && $err =~ /\b([45]\d\d)\b/) {
		$code = $1;
	}

	if ($raw_resp && ref($raw_resp) && $raw_resp->can('header')) {
		my $ra = $raw_resp->header('Retry-After');
		if (defined $ra && $ra =~ /^\s*(\d+(?:\.\d+)?)\s*$/) {
			$retry_after = $1 + 0;
		}
	}

	return ($code, $retry_after);
}

sub _is_retryable_error {
	my ($code, $err) = @_;
	return 1 if defined $code && ($code eq '503' || $code eq '429' || $code eq '502' || $code eq '504');
	return 1 if defined $err  && $err =~ /\b(?:503|429|502|504)\b|temporarily\s+unavailable|rate\s+limit|timed?\s*out/i;
	return 0;
}

sub _compute_backoff {
	my ($base, $attempt, $retry_after) = @_;
	my $wait = $base * (2 ** ($attempt - 1));
	if (defined $retry_after && $retry_after > $wait) {
		$wait = $retry_after;
	}
	$wait += rand($RETRY_JITTER_MAX) if $RETRY_JITTER_MAX > 0;
	$wait = MAX_RETRY_WAIT_SECS if $wait > MAX_RETRY_WAIT_SECS;
	return $wait;
}

# Queue a MusicBrainz WS/2 GET request honoring strict 1-in-flight serialization,
# response caching, and automatic exponential backoff retry on 503/429/5xx.
sub _mb_get {
	my ($url, $on_ok, $on_err) = @_;

	my $cached = _cache_get($url);
	if (defined $cached) {
		$log->is_debug && $log->debug("MusicBrainz cache hit: $url");
		$on_ok->($cached);
		return;
	}

	push @mb_queue, {
		url     => $url,
		on_ok   => $on_ok,
		on_err  => $on_err,
		attempt => 0,
	};
	_drain_mb_queue();
}

sub _drain_mb_queue {
	return if $mb_in_flight || $mb_timer_set || !@mb_queue;

	my $now = time();
	if ($now < $mb_next_allowed - 0.05) {
		my $wait = $mb_next_allowed - $now;
		$mb_timer_set = 1;
		Slim::Utils::Timers::setTimer(undef, $now + $wait, sub {
			$mb_timer_set = 0;
			_drain_mb_queue();
		});
		return;
	}

	my $job = shift @mb_queue;

	# Check cache again in case an identical queued request just populated it
	my $cached = _cache_get($job->{url});
	if (defined $cached) {
		$job->{on_ok}->($cached);
		_drain_mb_queue() if @mb_queue;
		return;
	}

	$mb_in_flight = 1;
	$log->is_debug && $log->debug("MusicBrainz GET (attempt $job->{attempt}): $job->{url}");

	my $http = Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $resp = shift;
			$mb_in_flight = 0;
			my $next_at = time() + $MB_MIN_INTERVAL;
			$mb_next_allowed = $next_at if $next_at > $mb_next_allowed;

			my $data = eval { _decode_json($resp->content) };
			if ($@ || ref($data) ne 'HASH') {
				$job->{on_err}->('Invalid JSON response from MusicBrainz');
			} else {
				_cache_put($job->{url}, $data);
				$job->{on_ok}->($data);
			}
			_drain_mb_queue() if @mb_queue;
		},
		sub {
			my ($resp, $err, $raw_resp) = @_;
			$mb_in_flight = 0;

			my ($code, $retry_after) = _extract_http_error_info($resp, $err, $raw_resp);
			$err ||= $code ? "HTTP $code" : 'Network error';

			if (_is_retryable_error($code, $err) && $job->{attempt} < MB_MAX_RETRIES) {
				$job->{attempt}++;
				my $wait = _compute_backoff($MB_RETRY_BASE, $job->{attempt}, $retry_after);
				my $next_at = time() + $wait;
				$mb_next_allowed = $next_at if $next_at > $mb_next_allowed;

				$log->info(sprintf(
					'MusicBrainz returned %s; retrying in %.1fs (attempt %d/%d)',
					$err, $wait, $job->{attempt}, MB_MAX_RETRIES,
				));
				unshift @mb_queue, $job;
				_drain_mb_queue();
				return;
			}

			my $next_at = time() + $MB_MIN_INTERVAL;
			$mb_next_allowed = $next_at if $next_at > $mb_next_allowed;

			$log->warn("MusicBrainz request failed ($job->{url}): $err");
			my $user_msg = ($code eq '503' || $code eq '429')
				? "MusicBrainz is busy (HTTP $code) even after retries. Please wait a few seconds and try again."
				: "MusicBrainz error: $err";
			$job->{on_err}->($user_msg);
			_drain_mb_queue() if @mb_queue;
		},
		{
			timeout => MB_HTTP_TIMEOUT,
			cache   => 1,
			expires => CACHE_TTL_SECS,
		},
	);

	$http->get(
		$job->{url},
		'User-Agent' => USER_AGENT,
		'Accept'     => 'application/json',
	);
}

# Fetch Cover Art Archive JSON index for a release or release-group, with caching
# and automatic retry on transient 5xx/429 errors (never retrying 404).
sub _caa_get {
	my ($path, $on_ok, $on_err, $attempt) = @_;
	$attempt ||= 0;
	my $url = CAA_BASE . $path;

	my $cached = _cache_get($url);
	if (defined $cached) {
		$log->is_debug && $log->debug("CAA cache hit: $url");
		$on_ok->($cached);
		return;
	}

	$log->is_debug && $log->debug("CAA GET (attempt $attempt): $url");

	my $http = Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $resp = shift;
			my $data = eval { _decode_json($resp->content) };
			if ($@ || ref($data) ne 'HASH') {
				$on_err->('Invalid JSON from Cover Art Archive');
			} else {
				_cache_put($url, $data);
				$on_ok->($data);
			}
		},
		sub {
			my ($resp, $err, $raw_resp) = @_;
			my ($code, $retry_after) = _extract_http_error_info($resp, $err, $raw_resp);

			if ($code ne '404' && _is_retryable_error($code, $err) && $attempt < CAA_MAX_RETRIES) {
				my $next_attempt = $attempt + 1;
				my $wait = _compute_backoff($CAA_RETRY_BASE, $next_attempt, $retry_after);
				$log->info(sprintf('Cover Art Archive returned %s; retrying in %.1fs', $err || "HTTP $code", $wait));
				Slim::Utils::Timers::setTimer(undef, time() + $wait, sub {
					_caa_get($path, $on_ok, $on_err, $next_attempt);
				});
				return;
			}

			$on_err->($code eq '404' ? '404' : ($err || "HTTP $code"));
		},
		{
			timeout => CAA_HTTP_TIMEOUT,
			cache   => 1,
			expires => CACHE_TTL_SECS,
		},
	);

	$http->get(
		$url,
		'User-Agent' => USER_AGENT,
		'Accept'     => 'application/json',
	);
}

# Public search entry point.
# $opts = {
#   artist      => 'Pink Floyd',
#   album       => 'The Dark Side of the Moon',
#   mbid        => optional MusicBrainz Release or Release-Group UUID,
#   prefer_size => 'full' | '1200' | '500',
# }
# $cb->({ candidates => [...], releases_checked => N, query => '...', error => undef | '...' })
sub search_covers {
	my ($opts, $cb) = @_;
	my $artist      = $opts->{artist}      // '';
	my $album       = $opts->{album}       // '';
	my $mbid        = $opts->{mbid}        // '';
	my $prefer_size = $opts->{prefer_size} || 'full';

	$mbid =~ s/^\s+|\s+$//g;

	# If caller supplied an explicit MBID, query Cover Art Archive directly first
	# so we avoid hitting MusicBrainz's 1 req/sec API whenever CAA already has the cover.
	if ($mbid ne '' && $mbid =~ $UUID_RE) {
		_search_by_mbid($mbid, $artist, $album, $prefer_size, $cb);
		return;
	}

	my $cleaned = clean_album_title($album);
	my $search_album = ($cleaned ne '') ? $cleaned : $album;
	my $query = build_release_query($artist, $search_album, 0);
	if ($query eq '') {
		$cb->({
			candidates       => [],
			releases_checked => 0,
			query            => '',
			error            => 'Please enter an album title, artist name, or MusicBrainz ID to search.',
		});
		return;
	}

	_search_releases_query($query, $artist, $search_album, $prefer_size, 0, $cb);
}

# CAA-first MBID lookup: tries coverartarchive.org/release/<mbid> and
# coverartarchive.org/release-group/<mbid> BEFORE touching musicbrainz.org.
sub _search_by_mbid {
	my ($mbid, $artist, $album, $prefer_size, $cb) = @_;

	my $stub_rel = {
		id              => $mbid,
		title           => $album  || 'Release',
		'artist-credit' => [ { name => $artist || '' } ],
	};

	# Step 1: Direct CAA release lookup (0 MusicBrainz API calls)
	_caa_get(
		"/release/$mbid",
		sub {
			my ($caa) = @_;
			my $cands = _extract_candidates($caa, $stub_rel, $prefer_size, 1);
			if (@$cands) {
				$cb->({
					candidates       => $cands,
					releases_checked => 1,
					query            => "mbid:$mbid",
				});
				return;
			}
			_search_by_mbid_fallback($mbid, $artist, $album, $prefer_size, $cb);
		},
		sub {
			# Step 2: Maybe the UUID is a release-group MBID — try CAA release-group directly
			_caa_get(
				"/release-group/$mbid",
				sub {
					my ($caa) = @_;
					my $rg_stub = {
						%$stub_rel,
						'release-group' => { id => $mbid },
					};
					my $cands = _extract_candidates($caa, $rg_stub, $prefer_size, 1);
					if (@$cands) {
						$cb->({
							candidates       => $cands,
							releases_checked => 1,
							query            => "release-group:$mbid",
						});
						return;
					}
					_search_by_mbid_fallback($mbid, $artist, $album, $prefer_size, $cb);
				},
				sub {
					_search_by_mbid_fallback($mbid, $artist, $album, $prefer_size, $cb);
				},
			);
		},
	);
}

# Fallback when direct CAA lookup for $mbid returned nothing: ask MusicBrainz for the
# release's release-group (to check its shared cover) or fall back to artist/album search.
sub _search_by_mbid_fallback {
	my ($mbid, $artist, $album, $prefer_size, $cb) = @_;

	my $rel_url = MB_API_BASE . '/release/' . uri_escape_utf8($mbid) . '?inc=artists+release-groups+media&fmt=json';
	_mb_get(
		$rel_url,
		sub {
			my ($rel) = @_;
			my $rg_id = ($rel->{'release-group'} && $rel->{'release-group'}->{id}) || '';
			if ($rg_id) {
				_fetch_caa_release_group($rg_id, $rel, $prefer_size, sub {
					my ($rg_cands) = @_;
					if (@$rg_cands) {
						$cb->({
							candidates       => $rg_cands,
							releases_checked => 1,
							query            => "mbid:$mbid",
						});
					} else {
						_fallback_to_text_search($mbid, $artist, $album, $prefer_size, $cb);
					}
				});
			} else {
				_fallback_to_text_search($mbid, $artist, $album, $prefer_size, $cb);
			}
		},
		sub {
			my ($err) = @_;
			my $cleaned = clean_album_title($album);
			my $q = build_release_query($artist, $cleaned || $album, 0);
			if ($q ne '' && $err !~ /busy \(HTTP (?:503|429)\)/i) {
				_search_releases_query($q, $artist, $cleaned || $album, $prefer_size, 0, $cb);
			} else {
				$cb->({
					candidates       => [],
					releases_checked => 0,
					query            => "mbid:$mbid",
					error            => $err,
				});
			}
		},
	);
}

sub _fallback_to_text_search {
	my ($mbid, $artist, $album, $prefer_size, $cb) = @_;
	my $cleaned = clean_album_title($album);
	my $q = build_release_query($artist, $cleaned || $album, 0);
	if ($q ne '') {
		_search_releases_query($q, $artist, $cleaned || $album, $prefer_size, 0, $cb);
	} else {
		$cb->({
			candidates       => [],
			releases_checked => 1,
			query            => "mbid:$mbid",
		});
	}
}

sub _search_releases_query {
	my ($query, $artist, $album, $prefer_size, $is_fallback, $cb) = @_;

	my $url = MB_API_BASE . '/release/?query=' . uri_escape_utf8($query) . '&fmt=json&limit=25';

	_mb_get(
		$url,
		sub {
			my ($data) = @_;
			my $releases = (ref($data->{releases}) eq 'ARRAY') ? $data->{releases} : [];

			my @ranked = rank_releases($releases);

			my @with_art = grep {
				$_->{'cover-art-archive'} && ($_->{'cover-art-archive'}->{front} || $_->{'cover-art-archive'}->{artwork})
			} @ranked;

			# If strict search returned nothing with cover art, try a relaxed query once
			if (!@with_art && !$is_fallback) {
				my $fb_query = build_release_query($artist, $album, 1);
				if ($fb_query ne '' && $fb_query ne $query) {
					_search_releases_query($fb_query, $artist, $album, $prefer_size, 1, $cb);
					return;
				}
			}

			my @to_check = @with_art ? @with_art : @ranked;
			if (scalar(@to_check) > MAX_RELEASES_FETCH) {
				@to_check = @to_check[0 .. MAX_RELEASES_FETCH - 1];
			}

			if (!@to_check) {
				$cb->({
					candidates       => [],
					releases_checked => 0,
					query            => $query,
				});
				return;
			}

			_fetch_caa_for_releases(\@to_check, $prefer_size, '', sub {
				my ($candidates) = @_;
				if (@$candidates) {
					$cb->({
						candidates       => $candidates,
						releases_checked => scalar(@to_check),
						query            => $query,
					});
					return;
				}

				# Last-ditch fallback: check release-group cover for top release
				my $top = $to_check[0];
				my $rg_id = ($top->{'release-group'} && $top->{'release-group'}->{id}) || '';
				if ($rg_id) {
					_fetch_caa_release_group($rg_id, $top, $prefer_size, sub {
						my ($rg_cands) = @_;
						$cb->({
							candidates       => $rg_cands,
							releases_checked => scalar(@to_check),
							query            => $query,
						});
					});
				} else {
					$cb->({
						candidates       => [],
						releases_checked => scalar(@to_check),
						query            => $query,
					});
				}
			});
		},
		sub {
			my ($err) = @_;
			$cb->({
				candidates       => [],
				releases_checked => 0,
				query            => $query,
				error            => $err,
			});
		},
	);
}

# Sort MusicBrainz releases so front-cover Official high-score matches come first.
sub rank_releases {
	my ($releases) = @_;
	return () if ref($releases) ne 'ARRAY';

	return sort {
		my $a_caa = $a->{'cover-art-archive'} || {};
		my $b_caa = $b->{'cover-art-archive'} || {};

		($b_caa->{front}   ? 1 : 0) <=> ($a_caa->{front}   ? 1 : 0)
			|| ($b_caa->{artwork} ? 1 : 0) <=> ($a_caa->{artwork} ? 1 : 0)
			|| ((($b->{status} // '') eq 'Official') ? 1 : 0) <=> ((($a->{status} // '') eq 'Official') ? 1 : 0)
			|| (($b->{score} // 0) <=> ($a->{score} // 0))
	} @$releases;
}

# Fetch Cover Art Archive metadata for a list of MusicBrainz releases with bounded concurrency.
sub _fetch_caa_for_releases {
	my ($releases, $prefer_size, $exact_mbid, $done_cb) = @_;

	my @queue = @$releases;
	my $total = scalar(@queue);
	if ($total == 0) {
		$done_cb->([]);
		return;
	}

	my $in_flight = 0;
	my $completed = 0;
	my %results_by_idx;
	my $next_idx = 0;

	my $pump;
	$pump = sub {
		while ($in_flight < CAA_CONCURRENCY && $next_idx < $total) {
			my $idx = $next_idx++;
			my $rel = $queue[$idx];
			my $id  = $rel->{id};
			if (!$id) {
				$completed++;
				next;
			}

			$in_flight++;
			_caa_get(
				"/release/$id",
				sub {
					my ($caa) = @_;
					my $is_exact = ($exact_mbid && lc($id) eq lc($exact_mbid)) ? 1 : 0;
					$results_by_idx{$idx} = _extract_candidates($caa, $rel, $prefer_size, $is_exact);
					$in_flight--;
					$completed++;
					if ($completed >= $total) {
						$done_cb->(_merge_dedup_candidates(\%results_by_idx, $total));
					} else {
						$pump->();
					}
				},
				sub {
					$results_by_idx{$idx} = [];
					$in_flight--;
					$completed++;
					if ($completed >= $total) {
						$done_cb->(_merge_dedup_candidates(\%results_by_idx, $total));
					} else {
						$pump->();
					}
				},
			);
		}

		if ($completed >= $total && $in_flight == 0) {
			$done_cb->(_merge_dedup_candidates(\%results_by_idx, $total));
		}
	};

	$pump->();
}

sub _fetch_caa_release_group {
	my ($rg_id, $rel, $prefer_size, $done_cb) = @_;
	_caa_get(
		"/release-group/$rg_id",
		sub {
			my ($caa) = @_;
			$done_cb->(_extract_candidates($caa, $rel, $prefer_size, 0));
		},
		sub {
			$done_cb->([]);
		},
	);
}

sub _merge_dedup_candidates {
	my ($by_idx, $total) = @_;
	my @merged;
	my %seen;

	for my $i (0 .. $total - 1) {
		my $list = $by_idx->{$i} || next;
		for my $cand (@$list) {
			my $key = $cand->{caa_id} || $cand->{image_url_full};
			next if !$key || $seen{$key}++;
			push @merged, $cand;
		}
	}

	# Front covers first, then exact MBID match
	@merged = sort {
		($b->{front} ? 1 : 0) <=> ($a->{front} ? 1 : 0)
			|| ($b->{is_exact_mbid} ? 1 : 0) <=> ($a->{is_exact_mbid} ? 1 : 0)
	} @merged;

	return \@merged;
}

# Format MusicBrainz artist-credit array into a readable string.
sub format_artist_credit {
	my ($ac) = @_;
	return '' if ref($ac) ne 'ARRAY';
	my $out = '';
	for my $part (@$ac) {
		if (ref($part) eq 'HASH') {
			$out .= ($part->{name} // ($part->{artist} ? $part->{artist}->{name} : '') // '');
			$out .= ($part->{joinphrase} // '');
		}
	}
	return $out;
}

# Format MusicBrainz media list (e.g. "CD", "2xVinyl", "Digital Media").
sub format_media {
	my ($media) = @_;
	return '' if ref($media) ne 'ARRAY' || !@$media;
	my %counts;
	my @order;
	for my $m (@$media) {
		my $fmt = $m->{format} || next;
		if (!$counts{$fmt}++) {
			push @order, $fmt;
		}
	}
	return join(' + ', map { $counts{$_} > 1 ? "$counts{$_}x $_" : $_ } @order);
}

# Extract candidate cover items from a Cover Art Archive response.
sub _extract_candidates {
	my ($caa, $rel, $prefer_size, $is_exact) = @_;
	return [] if ref($caa) ne 'HASH' || ref($caa->{images}) ne 'ARRAY';

	my $artist = format_artist_credit($rel->{'artist-credit'});
	my $format = format_media($rel->{media});
	my $rg_id  = ($rel->{'release-group'} && $rel->{'release-group'}->{id}) || '';

	my @front;
	my @other;

	for my $img (@{ $caa->{images} }) {
		next if ref($img) ne 'HASH';
		my $full_url = normalize_caa_url($img->{image});
		next if !$full_url;

		my $thumbs = ref($img->{thumbnails}) eq 'HASH' ? $img->{thumbnails} : {};
		my $url_1200 = normalize_caa_url($thumbs->{'1200'} || '');
		my $url_500  = normalize_caa_url($thumbs->{'500'}  || $thumbs->{large} || '');
		my $url_250  = normalize_caa_url($thumbs->{'250'}  || $thumbs->{small} || '');

		my $thumb_url = $url_500 || $url_250 || $full_url;

		my $select_url = $full_url;
		if ($prefer_size eq '1200' && $url_1200) {
			$select_url = $url_1200;
		} elsif ($prefer_size eq '500' && $url_500) {
			$select_url = $url_500;
		}

		my $types = ref($img->{types}) eq 'ARRAY' ? $img->{types} : [];
		my $is_front = $img->{front} ? 1 : (grep { lc($_) eq 'front' } @$types) ? 1 : 0;

		my $item = {
			caa_id            => defined $img->{id} ? "$img->{id}" : '',
			release_mbid      => $rel->{id}      // '',
			release_group_id  => $rg_id,
			title             => $rel->{title}   // '',
			artist            => $artist,
			date              => $rel->{date}    // '',
			country           => $rel->{country} // '',
			format            => $format,
			status            => $rel->{status}  // '',
			types             => $types,
			front             => $is_front,
			approved          => $img->{approved} ? 1 : 0,
			comment           => $img->{comment} // '',
			is_exact_mbid     => $is_exact ? 1 : 0,
			thumb_url         => $thumb_url,
			image_url_full    => $full_url,
			image_url_1200    => $url_1200,
			image_url_500     => $url_500,
			select_url        => $select_url,
		};

		if ($is_front) {
			push @front, $item;
		} else {
			push @other, $item;
		}
	}

	# Prefer front covers; include other images only if no front cover exists for this release
	return @front ? \@front : \@other;
}

# Download a selected cover image asynchronously with transient retry and integrity check.
sub download_cover {
	my ($url, $on_ok, $on_err, $attempt) = @_;
	$attempt ||= 0;
	$url = normalize_caa_url($url);

	if (!is_allowed_cover_url($url)) {
		$on_err->('Refused to download from untrusted URL (only MusicBrainz / Cover Art Archive URLs are allowed).');
		return;
	}

	$log->info("Downloading replacement cover art from $url");

	my $http = Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $resp = shift;
			my $bytes = $resp->content;
			if (!defined $bytes || length($bytes) == 0) {
				$on_err->('Downloaded cover art was empty.');
				return;
			}

			my $info = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(
				\$bytes,
				min_size   => 1,
				deep_check => 1,
			);

			if (!$info->{valid}) {
				$on_err->('Downloaded file is not a valid image: ' . ($info->{reason} || 'unknown error'));
				return;
			}

			$on_ok->(\$bytes, $info);
		},
		sub {
			my ($resp, $err, $raw_resp) = @_;
			my ($code, $retry_after) = _extract_http_error_info($resp, $err, $raw_resp);

			if (_is_retryable_error($code, $err) && $attempt < CAA_MAX_RETRIES) {
				my $next_attempt = $attempt + 1;
				my $wait = _compute_backoff($CAA_RETRY_BASE, $next_attempt, $retry_after);
				$log->info(sprintf('Cover download got %s; retrying in %.1fs', $err || "HTTP $code", $wait));
				Slim::Utils::Timers::setTimer(undef, time() + $wait, sub {
					download_cover($url, $on_ok, $on_err, $next_attempt);
				});
				return;
			}

			$err ||= $code ? "HTTP $code" : 'Download failed';
			$log->warn("Failed to download cover art ($url): $err");
			$on_err->("Failed to download cover art: $err");
		},
		{
			timeout => DOWNLOAD_TIMEOUT,
		},
	);

	$http->get(
		$url,
		'User-Agent' => USER_AGENT,
	);
}

1;
