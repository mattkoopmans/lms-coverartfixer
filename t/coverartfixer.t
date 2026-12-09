#!/usr/bin/env perl
use strict;
use warnings;

use FindBin;
use File::Temp qw(tempdir);
use File::Spec;
use File::Path qw(make_path);
use JSON::PP qw(encode_json decode_json);
use Test::More;

# ---------------------------------------------------------------------------
# Lightweight in-memory mocks for Lyrion Music Server (Slim::*) modules
# so we can test the real plugin modules end-to-end without a running LMS.
# ---------------------------------------------------------------------------
BEGIN {
	# Point Plugins::CoverArtFixer::* to this repo root
	my $repo_root = File::Spec->catdir($FindBin::Bin, '..');
	unshift @INC, sub {
		my ($self, $filename) = @_;
		if ($filename =~ m{^Plugins/CoverArtFixer/(.+\.pm)$}) {
			my $real = File::Spec->catfile($repo_root, $1);
			if (-f $real) {
				open my $fh, '<', $real or die "Cannot open $real: $!";
				return $fh;
			}
		}
		return undef;
	};

	# main::WEBUI flag
	*main::WEBUI = sub () { 1 };

	# Mock Slim::Plugin::Base
	{
		package Slim::Plugin::Base;
		sub initPlugin { }
		$INC{'Slim/Plugin/Base.pm'} = 1;
	}

	# Mock Slim::Utils::Log
	{
		package Slim::Utils::Log;
		use Exporter 'import';
		our @EXPORT = qw(logger);
		my $LOGGER = bless {}, 'MockLogger';
		sub addLogCategory { return $LOGGER }
		sub logger         { return $LOGGER }
		$INC{'Slim/Utils/Log.pm'} = 1;

		package MockLogger;
		sub is_debug { 0 }
		sub debug    { }
		sub info     { }
		sub warn     { }
		sub error    { }
	}

	# Mock Slim::Utils::Prefs
	{
		package Slim::Utils::Prefs;
		use Exporter 'import';
		our @EXPORT = qw(preferences);
		my %STORE;
		sub preferences {
			my ($ns) = @_;
			$STORE{$ns} ||= bless { ns => $ns, data => {} }, 'MockPrefs';
			return $STORE{$ns};
		}
		$INC{'Slim/Utils/Prefs.pm'} = 1;

		package MockPrefs;
		sub init {
			my ($self, $defaults) = @_;
			for my $k (keys %$defaults) {
				$self->{data}{$k} = $defaults->{$k} if !exists $self->{data}{$k};
			}
		}
		sub get { $_[0]->{data}{ $_[1] } }
		sub set { $_[0]->{data}{ $_[1] } = $_[2] }
	}

	# Mock Slim::Utils::Strings
	{
		package Slim::Utils::Strings;
		use Exporter 'import';
		our @EXPORT_OK = qw(string cstring);
		sub string  { return $_[0] }
		sub cstring { return $_[1] }
		$INC{'Slim/Utils/Strings.pm'} = 1;
	}

	# Mock Slim::Utils::Misc
	{
		package Slim::Utils::Misc;
		use URI::Escape qw(uri_unescape);
		sub pathFromFileURL {
			my ($url) = @_;
			return undef if !defined $url || $url !~ m{^file://(.*)$};
			return uri_unescape($1);
		}
		$INC{'Slim/Utils/Misc.pm'} = 1;
	}

	# Mock Slim::Utils::Timers (executes timers when flushed in tests)
	{
		package Slim::Utils::Timers;
		our @TIMERS;
		sub setTimer {
			my ($obj, $when, $cb, @args) = @_;
			push @TIMERS, [ $obj, $cb, \@args ];
		}
		sub killTimers {
			my ($obj, $cb) = @_;
			@TIMERS = grep { $_->[1] != $cb } @TIMERS;
		}
		sub flush_all {
			my $guard = 0;
			while (@TIMERS && $guard++ < 100) {
				my $t = shift @TIMERS;
				$t->[1]->($t->[0], @{ $t->[2] });
			}
		}
		$INC{'Slim/Utils/Timers.pm'} = 1;
	}

	# Mock Slim::Web::HTTP::CSRF, Slim::Web::HTTP, Slim::Web::Pages, Slim::Web::Settings
	{
		package Slim::Web::HTTP::CSRF;
		sub protectName { return $_[1] }
		sub protectURI  { return $_[1] }
		$INC{'Slim/Web/HTTP/CSRF.pm'} = 1;

		package Slim::Web::HTTP;
		sub filltemplatefile {
			my ($tpl, $params) = @_;
			return { template => $tpl, params => $params };
		}
		$INC{'Slim/Web/HTTP.pm'} = 1;

		package Slim::Web::Pages;
		our %PAGES;
		our %LINKS;
		sub addPageFunction {
			my ($class, $re, $cb) = @_;
			$PAGES{"$re"} = $cb;
		}
		sub addPageLinks {
			my ($class, $section, $links) = @_;
			$LINKS{$section} = $links;
		}
		$INC{'Slim/Web/Pages.pm'} = 1;

		package Slim::Web::Settings;
		sub new { bless {}, shift }
		sub handler {
			my ($self, $client, $params) = @_;
			if ($params->{saveSettings}) {
				my ($prefs, @keys) = $self->prefs();
				for my $k (@keys) {
					$prefs->set($k, $params->{"pref_$k"}) if exists $params->{"pref_$k"};
				}
			}
			return { page => $self->page(), params => $params };
		}
		$INC{'Slim/Web/Settings.pm'} = 1;
	}

	# Mock Slim::Control::Request
	{
		package Slim::Control::Request;
		our %DISPATCH;
		our @SUBSCRIPTIONS;
		sub addDispatch {
			my ($terms, $def) = @_;
			$DISPATCH{ join(' ', @$terms) } = $def;
		}
		sub subscribe {
			my ($cb, $events) = @_;
			push @SUBSCRIPTIONS, { cb => $cb, events => $events };
		}
		sub unsubscribe {
			my ($cb) = @_;
			@SUBSCRIPTIONS = grep { $_->{cb} != $cb } @SUBSCRIPTIONS;
		}
		sub new_mock {
			my ($class, %params) = @_;
			return bless {
				params     => \%params,
				results    => {},
				processing => 0,
				done       => 0,
			}, $class;
		}
		sub getParam {
			my ($self, $k) = @_;
			return $self->{params}{$k};
		}
		sub setStatusProcessing { $_[0]->{processing} = 1 }
		sub setStatusDone       { $_[0]->{done} = 1 }
		sub addResult {
			my ($self, $k, $v) = @_;
			$self->{results}{$k} = $v;
		}
		sub addResultLoop {
			my ($self, $loop, $idx, $k, $v) = @_;
			$self->{results}{$loop}[$idx]{$k} = $v;
		}
		$INC{'Slim/Control/Request.pm'} = 1;
	}

	# Mock Slim::Utils::OSDetect, Slim::Utils::Network, Slim::Menu::AlbumInfo
	{
		package Slim::Utils::OSDetect;
		our $PREFS_DIR;
		sub dirsFor {
			my ($what) = @_;
			return $PREFS_DIR if $what eq 'prefs';
			return undef;
		}
		$INC{'Slim/Utils/OSDetect.pm'} = 1;

		package Slim::Utils::Network;
		sub serverURL { return 'http://127.0.0.1:9000' }
		$INC{'Slim/Utils/Network.pm'} = 1;

		package Slim::Menu::AlbumInfo;
		our %PROVIDERS;
		sub registerInfoProvider {
			my ($class, $name, %opts) = @_;
			$PROVIDERS{$name} = \%opts;
		}
		$INC{'Slim/Menu/AlbumInfo.pm'} = 1;
	}

	# Mock Slim::Utils::ArtworkCache
	{
		package Slim::Utils::ArtworkCache;
		our @REMOVED;
		sub new    { bless {}, shift }
		sub remove { my ($self, $id) = @_; push @REMOVED, $id }
		$INC{'Slim/Utils/ArtworkCache.pm'} = 1;
	}

	# Mock Slim::Schema & Slim::Schema::Track (in-memory albums & tracks tables)
	{
		package Slim::Schema;
		our %ALBUMS;
		our %TRACKS;
		sub dbh { return bless { AutoCommit => 1 }, 'MockDBH' }
		$INC{'Slim/Schema.pm'} = 1;

		package Slim::Schema::Track;
		use Digest::MD5 qw(md5_hex);
		sub generateCoverId {
			my ($class, $args) = @_;
			return substr(md5_hex(join('|', $args->{cover} // '', $args->{size} // 0, $args->{mtime} // 0)), 0, 8);
		}
		$INC{'Slim/Schema/Track.pm'} = 1;

		package MockDBH;
		sub prepare        { bless { sql => $_[1] }, 'MockSTH' }
		sub prepare_cached { bless { sql => $_[1] }, 'MockSTH' }
		sub selectrow_array {
			my ($self, $sql, $attr, @bind) = @_;
			if ($sql =~ /SELECT artwork FROM albums WHERE id = \?/i) {
				my $a = $Slim::Schema::ALBUMS{ $bind[0] };
				return $a ? ($a->{artwork}) : ();
			}
			return ();
		}

		package MockSTH;
		sub execute {
			my ($self, @bind) = @_;
			my $sql = $self->{sql};
			$self->{rows} = [];

			if ($sql =~ /FROM albums a/i && $sql =~ /WHERE EXISTS/i) {
				for my $id (sort { $a <=> $b } keys %Slim::Schema::ALBUMS) {
					my $a = $Slim::Schema::ALBUMS{$id};
					my @t = grep { $_->{album} == $id && $_->{audio} && $_->{url} =~ /^file:\/\// } values %Slim::Schema::TRACKS;
					push @{ $self->{rows} }, { %$a } if @t;
				}
			}
			elsif ($sql =~ /FROM albums a/i && $sql =~ /WHERE a\.id = \?/i) {
				my $a = $Slim::Schema::ALBUMS{ $bind[0] };
				push @{ $self->{rows} }, { %$a } if $a;
			}
			elsif ($sql =~ /FROM tracks/i && $sql =~ /WHERE album = \?/i) {
				my @t = sort { $a->{id} <=> $b->{id} }
					grep { $_->{album} == $bind[0] && $_->{audio} && $_->{url} =~ /^file:\/\// }
					values %Slim::Schema::TRACKS;
				$self->{rows} = [ map { { %$_ } } @t ];
			}
			elsif ($sql =~ /FROM tracks/i && $sql =~ /WHERE audio = 1/i) {
				my @t = sort { $a->{id} <=> $b->{id} }
					grep { $_->{audio} && $_->{url} =~ /^file:\/\// }
					values %Slim::Schema::TRACKS;
				$self->{rows} = [ map { { %$_ } } @t ];
			}
			elsif ($sql =~ /UPDATE tracks SET cover = \?, coverid = \?, cover_cached = NULL WHERE id = \?/i) {
				my ($cover, $coverid, $tid) = @bind;
				if (my $t = $Slim::Schema::TRACKS{$tid}) {
					$t->{cover}        = $cover;
					$t->{coverid}      = $coverid;
					$t->{cover_cached} = undef;
				}
			}
			elsif ($sql =~ /UPDATE albums SET artwork = \? WHERE id = \?/i) {
				my ($artwork, $aid) = @bind;
				if (my $a = $Slim::Schema::ALBUMS{$aid}) {
					$a->{artwork} = $artwork;
				}
			}
			$self->{idx} = 0;
			return 1;
		}
		sub fetchrow_hashref {
			my ($self) = @_;
			return undef if $self->{idx} >= scalar(@{ $self->{rows} });
			return $self->{rows}[ $self->{idx}++ ];
		}
		sub finish { }
	}

	# Mock Slim::Networking::SimpleAsyncHTTP
	{
		package Slim::Networking::SimpleAsyncHTTP;
		our $HANDLER; # sub ($url, \%headers) -> { ok => 1, content => '...' } or { ok => 0, code => 404, error => '...' }
		our @REQUESTS;

		sub new {
			my ($class, $cb, $ecb, $params) = @_;
			return bless { cb => $cb, ecb => $ecb, params => $params }, $class;
		}

		sub get {
			my ($self, $url, %headers) = @_;
			push @REQUESTS, { url => $url, headers => \%headers };
			my $res = $HANDLER ? $HANDLER->($url, \%headers) : { ok => 0, code => 500, error => 'No mock handler' };
			my $resp = bless { content => $res->{content}, code => $res->{code} // 200 }, 'MockHTTPResp';
			if ($res->{ok}) {
				$self->{cb}->($resp);
			} else {
				$self->{ecb}->($resp, $res->{error});
			}
		}
		$INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = 1;

		package MockHTTPResp;
		sub content { $_[0]->{content} }
		sub code    { $_[0]->{code} }
	}

	# Mock Audio::Scan for embedded cover art test
	{
		package Audio::Scan;
		our %EMBEDDED_BY_PATH;
		sub scan {
			my ($class, $path) = @_;
			my $blob = $EMBEDDED_BY_PATH{$path};
			return {} if !defined $blob;
			return {
				tags => {
					ALLPICTURES => [
						{ picture_type => 3, image_data => $blob },
					],
				},
			};
		}
		$INC{'Audio/Scan.pm'} = 1;
	}
}

# ---------------------------------------------------------------------------
# Helpers to synthesize minimal structurally valid & corrupted images
# ---------------------------------------------------------------------------
sub make_jpeg {
	my ($w, $h, %opts) = @_;
	my $sof0 = "\xFF\xC0" . pack('n C n n C C3', 11, 8, $h, $w, 1, 1, 0x11, 0);
	my $sos  = "\xFF\xDA" . pack('n C C2 C3', 8, 1, 1, 0, 0, 63, 0);
	my $body = "\x12\x34\x56\x78";
	my $eoi  = $opts{omit_eoi} ? '' : "\xFF\xD9";
	return "\xFF\xD8" . ($opts{omit_sof} ? '' : $sof0) . $sos . $body . $eoi;
}

sub make_png {
	my ($w, $h, %opts) = @_;
	my $sig  = "\x89PNG\r\n\x1A\n";
	my $ihdr_data = pack('NNCCCCC', $w, $h, 8, 2, 0, 0, 0);
	my $ihdr = pack('Na4', length($ihdr_data), 'IHDR') . $ihdr_data . "\x00\x00\x00\x00";
	my $idat_data = "fakecompresseddata";
	my $idat = $opts{omit_idat} ? '' : (pack('Na4', length($idat_data), 'IDAT') . $idat_data . "\x00\x00\x00\x00");
	my $iend = $opts{omit_iend} ? '' : (pack('Na4', 0, 'IEND') . "\x00\x00\x00\x00");
	return $sig . $ihdr . $idat . $iend;
}

sub make_gif {
	my ($w, $h, %opts) = @_;
	my $hdr = 'GIF89a' . pack('vvCCC', $w, $h, 0, 0, 0);
	my $trailer = $opts{omit_trailer} ? "\x00\x00\x00" : "\x00\x3B";
	return $hdr . $trailer;
}

sub make_webp_vp8l {
	my ($w, $h) = @_;
	my $bits = (($w - 1) & 0x3FFF) | ((($h - 1) & 0x3FFF) << 14);
	my $payload = "\x2F" . pack('V', $bits) . ("\x00" x 16);
	my $chunk   = 'VP8L' . pack('V', length($payload)) . $payload;
	return 'RIFF' . pack('V', 4 + length($chunk)) . 'WEBP' . $chunk;
}

sub make_bmp {
	my ($w, $h) = @_;
	my $dib = pack('VllvvVVllVV', 40, $w, $h, 1, 24, 0, 12, 2835, 2835, 0, 0);
	my $pixels = "\x00" x 12;
	my $total = 14 + length($dib) + length($pixels);
	my $hdr = 'BM' . pack('VvvV', $total, 0, 0, 14 + length($dib));
	return $hdr . $dib . $pixels;
}

sub write_bin {
	my ($path, $bytes) = @_;
	open my $fh, '>:raw', $path or die "Cannot write $path: $!";
	print {$fh} $bytes;
	close $fh;
}

# ---------------------------------------------------------------------------
# Load real plugin modules
# ---------------------------------------------------------------------------
use_ok('Plugins::CoverArtFixer::ImageInspector');
use_ok('Plugins::CoverArtFixer::MusicBrainz');
use_ok('Plugins::CoverArtFixer::Scanner');
use_ok('Plugins::CoverArtFixer::CoverSaver');
use_ok('Plugins::CoverArtFixer::Settings');
use_ok('Plugins::CoverArtFixer::Plugin');

# ---------------------------------------------------------------------------
# 1. ImageInspector tests
# ---------------------------------------------------------------------------
subtest 'ImageInspector classifies valid, small, corrupted, and missing images' => sub {
	my $tmp = tempdir(CLEANUP => 1);

	my $missing = Plugins::CoverArtFixer::ImageInspector::inspect_file(File::Spec->catfile($tmp, 'nope.jpg'));
	is($missing->{status}, 'missing', 'missing file classified as missing');

	my $ok_jpg = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_jpeg(1000, 1000), min_size => 500, deep_check => 0);
	is($ok_jpg->{status}, 'ok', '1000x1000 JPEG is ok');
	is($ok_jpg->{width}, 1000, 'JPEG width parsed');
	is($ok_jpg->{height}, 1000, 'JPEG height parsed');
	is($ok_jpg->{ext}, 'jpg', 'JPEG ext is jpg');

	my $small_jpg = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_jpeg(300, 300), min_size => 500, deep_check => 0);
	is($small_jpg->{status}, 'small', '300x300 JPEG is small');

	my $trunc_jpg = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_jpeg(1000, 1000, omit_eoi => 1), min_size => 500, deep_check => 0);
	is($trunc_jpg->{status}, 'corrupted', 'JPEG missing EOI is corrupted');
	like($trunc_jpg->{reason}, qr/EOI/i, 'reason mentions EOI');

	my $nosof_jpg = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_jpeg(1000, 1000, omit_sof => 1), min_size => 500, deep_check => 0);
	is($nosof_jpg->{status}, 'corrupted', 'JPEG missing SOF is corrupted');

	my $ok_png = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_png(800, 800), min_size => 500, deep_check => 0);
	is($ok_png->{status}, 'ok', '800x800 PNG is ok');
	is($ok_png->{ext}, 'png', 'PNG ext is png');

	my $bad_png = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_png(800, 800, omit_iend => 1), min_size => 500, deep_check => 0);
	is($bad_png->{status}, 'corrupted', 'PNG missing IEND is corrupted');

	my $ok_gif = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_gif(600, 600), min_size => 500, deep_check => 0);
	is($ok_gif->{status}, 'ok', '600x600 GIF is ok');

	my $bad_gif = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_gif(600, 600, omit_trailer => 1), min_size => 500, deep_check => 0);
	is($bad_gif->{status}, 'corrupted', 'GIF missing trailer is corrupted');

	my $ok_webp = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_webp_vp8l(700, 700), min_size => 500, deep_check => 0);
	is($ok_webp->{status}, 'ok', '700x700 WebP VP8L is ok');
	is($ok_webp->{width}, 700, 'WebP width parsed');

	my $ok_bmp = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(make_bmp(600, 600), min_size => 500, deep_check => 0);
	is($ok_bmp->{status}, 'ok', '600x600 BMP is ok');

	my $html_path = File::Spec->catfile($tmp, 'cover.jpg');
	write_bin($html_path, '<!DOCTYPE html><html><body>404 Not Found</body></html>');
	my $html_res = Plugins::CoverArtFixer::ImageInspector::inspect_file($html_path);
	is($html_res->{status}, 'corrupted', 'HTML saved as cover.jpg is corrupted');
	like($html_res->{reason}, qr/HTML/i, 'detects HTML hint');

	my $empty_path = File::Spec->catfile($tmp, 'empty.jpg');
	write_bin($empty_path, '');
	my $empty_res = Plugins::CoverArtFixer::ImageInspector::inspect_file($empty_path);
	is($empty_res->{status}, 'corrupted', '0-byte file is corrupted');
};

# ---------------------------------------------------------------------------
# 2. MusicBrainz helpers & async search/download tests
# ---------------------------------------------------------------------------
subtest 'MusicBrainz query building, URL policy, search, and download' => sub {
	is(
		Plugins::CoverArtFixer::MusicBrainz::build_release_query('Pink Floyd', 'Dark Side: Live!', 0),
		'release:"Dark Side\: Live\!" AND artist:"Pink Floyd"',
		'strict Lucene query escapes special characters'
	);
	is(
		Plugins::CoverArtFixer::MusicBrainz::build_release_query('Various Artists', 'Now 99', 0),
		'release:"Now 99"',
		'Various Artists omits artist filter'
	);
	is(
		Plugins::CoverArtFixer::MusicBrainz::clean_album_title('Abbey Road (2019 Remaster)'),
		'Abbey Road',
		'clean_album_title strips remaster suffix'
	);
	is(
		Plugins::CoverArtFixer::MusicBrainz::normalize_caa_url('http://coverartarchive.org/release/abc/1.jpg'),
		'https://coverartarchive.org/release/abc/1.jpg',
		'normalizes CAA HTTP URL to HTTPS'
	);
	ok(Plugins::CoverArtFixer::MusicBrainz::is_allowed_cover_url('https://coverartarchive.org/release/abc/front'), 'allows coverartarchive.org');
	ok(Plugins::CoverArtFixer::MusicBrainz::is_allowed_cover_url('https://ia800100.us.archive.org/1/items/mbid-123/img.jpg'), 'allows *.archive.org');
	ok(!Plugins::CoverArtFixer::MusicBrainz::is_allowed_cover_url('http://127.0.0.1:9000/secret'), 'blocks local SSRF URL');
	ok(!Plugins::CoverArtFixer::MusicBrainz::is_allowed_cover_url('https://evil.example.com/cover.jpg'), 'blocks untrusted domain');

	# Mock MusicBrainz + CAA responses
	my $mbid = '11111111-2222-3333-4444-555555555555';
	my $valid_jpg = make_jpeg(1200, 1200);

	local $Slim::Networking::SimpleAsyncHTTP::HANDLER = sub {
		my ($url) = @_;
		if ($url =~ m{musicbrainz\.org/ws/2/release/\?}) {
			return {
				ok      => 1,
				content => encode_json({
					releases => [
						{
							id                  => $mbid,
							title               => 'Kind of Blue',
							status              => 'Official',
							date                => '1959-08-17',
							country             => 'US',
							score               => 100,
							'artist-credit'     => [ { name => 'Miles Davis' } ],
							media               => [ { format => 'CD' } ],
							'cover-art-archive' => { front => JSON::PP::true, artwork => JSON::PP::true },
						},
					],
				}),
			};
		}
		if ($url =~ m{coverartarchive\.org/release/\Q$mbid\E$}) {
			return {
				ok      => 1,
				content => encode_json({
					images => [
						{
							id         => '999001',
							front      => JSON::PP::true,
							approved   => JSON::PP::true,
							types      => ['Front'],
							image      => "http://coverartarchive.org/release/$mbid/999001.jpg",
							thumbnails => {
								'500'  => "http://coverartarchive.org/release/$mbid/999001-500.jpg",
								'1200' => "http://coverartarchive.org/release/$mbid/999001-1200.jpg",
							},
						},
					],
				}),
			};
		}
		if ($url =~ m{999001\.jpg$}) {
			return { ok => 1, content => $valid_jpg };
		}
		if ($url =~ m{bad\.jpg$}) {
			return { ok => 1, content => '<html>error</html>' };
		}
		return { ok => 0, code => 404, error => 'Not found' };
	};

	my $search_result;
	Plugins::CoverArtFixer::MusicBrainz::search_covers(
		{ artist => 'Miles Davis', album => 'Kind of Blue', prefer_size => 'full' },
		sub { $search_result = shift },
	);
	Slim::Utils::Timers::flush_all();

	ok($search_result && !$search_result->{error}, 'search_covers succeeded');
	is(scalar(@{ $search_result->{candidates} }), 1, 'found 1 cover candidate');
	is($search_result->{candidates}[0]{image_url_full}, "https://coverartarchive.org/release/$mbid/999001.jpg", 'upgraded candidate URL to HTTPS');
	is($search_result->{candidates}[0]{format}, 'CD', 'formatted media type');

	# Download valid cover
	my ($dl_ref, $dl_info, $dl_err);
	Plugins::CoverArtFixer::MusicBrainz::download_cover(
		"https://coverartarchive.org/release/$mbid/999001.jpg",
		sub { ($dl_ref, $dl_info) = @_ },
		sub { $dl_err = shift },
	);
	ok(!$dl_err && $dl_info && $dl_info->{valid}, 'download_cover accepted valid 1200x1200 JPEG');
	is($dl_info->{width}, 1200, 'downloaded image width verified');

	# Download corrupted payload must be rejected
	my $bad_err;
	Plugins::CoverArtFixer::MusicBrainz::download_cover(
		"https://coverartarchive.org/release/$mbid/bad.jpg",
		sub { fail('should not succeed for HTML payload') },
		sub { $bad_err = shift },
	);
	like($bad_err, qr/not a valid image/i, 'download_cover rejected HTML response');
};

# ---------------------------------------------------------------------------
# 2b. MusicBrainz 503 retry, CAA-first MBID lookup, and response caching
# ---------------------------------------------------------------------------
subtest 'MusicBrainz avoids 503s via CAA-first MBID lookup, 503 backoff retry, and caching' => sub {
	no warnings 'once';
	local $Plugins::CoverArtFixer::MusicBrainz::MB_MIN_INTERVAL  = 0;
	local $Plugins::CoverArtFixer::MusicBrainz::MB_RETRY_BASE    = 0;
	local $Plugins::CoverArtFixer::MusicBrainz::CAA_RETRY_BASE   = 0;
	local $Plugins::CoverArtFixer::MusicBrainz::RETRY_JITTER_MAX = 0;

	Plugins::CoverArtFixer::MusicBrainz::reset_rate_limit();

	# 1. CAA-first MBID lookup makes ZERO musicbrainz.org calls when CAA has artwork
	my $mbid_caa = '22222222-3333-4444-5555-666666666666';
	my $mb_hits  = 0;
	my $caa_hits = 0;
	local $Slim::Networking::SimpleAsyncHTTP::HANDLER = sub {
		my ($url) = @_;
		if ($url =~ m{musicbrainz\.org}) {
			$mb_hits++;
			return { ok => 0, code => 503, error => '503 Service Temporarily Unavailable' };
		}
		if ($url =~ m{coverartarchive\.org/release/\Q$mbid_caa\E$}) {
			$caa_hits++;
			return {
				ok      => 1,
				content => encode_json({
					images => [ {
						id         => '555001',
						front      => JSON::PP::true,
						approved   => JSON::PP::true,
						types      => ['Front'],
						image      => "https://coverartarchive.org/release/$mbid_caa/555001.jpg",
						thumbnails => { '500' => "https://coverartarchive.org/release/$mbid_caa/555001-500.jpg" },
					} ],
				}),
			};
		}
		return { ok => 0, code => 404, error => 'Not found' };
	};

	my $caa_first_res;
	Plugins::CoverArtFixer::MusicBrainz::search_covers(
		{ artist => 'Doe Maar', album => 'Doe De Dub', mbid => $mbid_caa, prefer_size => 'full' },
		sub { $caa_first_res = shift },
	);
	Slim::Utils::Timers::flush_all();

	is($mb_hits,  0, 'MBID search skipped musicbrainz.org completely when CAA had cover');
	is($caa_hits, 1, 'MBID search queried Cover Art Archive directly');
	is(scalar(@{ $caa_first_res->{candidates} || [] }), 1, 'returned candidate from CAA directly');
	is($caa_first_res->{candidates}[0]{is_exact_mbid}, 1, 'marked candidate as exact MBID match');

	# 2. Cached repeat query makes 0 additional HTTP requests
	my $cached_res;
	Plugins::CoverArtFixer::MusicBrainz::search_covers(
		{ artist => 'Doe Maar', album => 'Doe De Dub', mbid => $mbid_caa, prefer_size => 'full' },
		sub { $cached_res = shift },
	);
	is($caa_hits, 1, 'repeat search served from cache with 0 extra CAA hits');
	is(scalar(@{ $cached_res->{candidates} || [] }), 1, 'cached search returned candidate');

	# 3. MusicBrainz 503 retry succeeds after two transient 503s (and cleans edition suffix upfront)
	Plugins::CoverArtFixer::MusicBrainz::reset_rate_limit();
	my $mb_attempts = 0;
	my $seen_query  = '';
	my $rel_id      = '33333333-4444-5555-6666-777777777777';
	local $Slim::Networking::SimpleAsyncHTTP::HANDLER = sub {
		my ($url) = @_;
		if ($url =~ m{musicbrainz\.org/ws/2/release/\?}) {
			$mb_attempts++;
			$seen_query = $url;
			if ($mb_attempts <= 2) {
				return { ok => 0, code => 503, error => '503 Service Temporarily Unavailable' };
			}
			return {
				ok      => 1,
				content => encode_json({
					releases => [ {
						id                  => $rel_id,
						title               => 'Abbey Road',
						status              => 'Official',
						date                => '1969',
						country             => 'GB',
						score               => 100,
						'artist-credit'     => [ { name => 'The Beatles' } ],
						media               => [ { format => 'Vinyl' } ],
						'cover-art-archive' => { front => JSON::PP::true, artwork => JSON::PP::true },
					} ],
				}),
			};
		}
		if ($url =~ m{coverartarchive\.org/release/\Q$rel_id\E$}) {
			return {
				ok      => 1,
				content => encode_json({
					images => [ {
						id         => '888001',
						front      => JSON::PP::true,
						approved   => JSON::PP::true,
						types      => ['Front'],
						image      => "https://coverartarchive.org/release/$rel_id/888001.jpg",
						thumbnails => { '500' => "https://coverartarchive.org/release/$rel_id/888001-500.jpg" },
					} ],
				}),
			};
		}
		return { ok => 0, code => 404, error => 'Not found' };
	};

	my $retry_res;
	Plugins::CoverArtFixer::MusicBrainz::search_covers(
		{ artist => 'The Beatles', album => 'Abbey Road (2019 Remaster)', prefer_size => 'full' },
		sub { $retry_res = shift },
	);
	Slim::Utils::Timers::flush_all();

	is($mb_attempts, 3, 'automatically retried MusicBrainz 503 twice and succeeded on 3rd attempt');
	ok($retry_res && !$retry_res->{error}, 'search succeeded after transient 503s');
	is(scalar(@{ $retry_res->{candidates} || [] }), 1, 'found cover after retry');
	unlike($seen_query, qr/Remaster/i, 'cleaned edition suffix before first MusicBrainz query');

	# 4. Persistent 503 exhausts retries and returns a clear user-friendly message
	Plugins::CoverArtFixer::MusicBrainz::reset_rate_limit();
	my $fail_attempts = 0;
	local $Slim::Networking::SimpleAsyncHTTP::HANDLER = sub {
		my ($url) = @_;
		$fail_attempts++;
		return { ok => 0, code => 503, error => '503 Service Temporarily Unavailable' };
	};

	my $fail_res;
	Plugins::CoverArtFixer::MusicBrainz::search_covers(
		{ artist => 'Busy Artist', album => 'Busy Album', prefer_size => 'full' },
		sub { $fail_res = shift },
	);
	Slim::Utils::Timers::flush_all();

	is($fail_attempts, 4, 'attempted initial request + 3 retries before failing');
	like($fail_res->{error}, qr/busy \(HTTP 503\)/i, 'returns friendly busy message after exhausting retries');
};

# ---------------------------------------------------------------------------
# 3. End-to-end Plugin, Scanner, CoverSaver, and CLI/JSON-RPC tests
# ---------------------------------------------------------------------------
subtest 'End-to-end scan, filter, search, apply cover, and DB/cache refresh' => sub {
	my $lib = tempdir(CLEANUP => 1);

	my $dir_missing   = File::Spec->catdir($lib, 'Artist A', 'Missing Album');
	my $dir_small     = File::Spec->catdir($lib, 'Artist B', 'Small Album');
	my $dir_corrupt   = File::Spec->catdir($lib, 'Artist C', 'Corrupt Album');
	my $dir_ok        = File::Spec->catdir($lib, 'Artist D', 'Good Album');
	my $dir_embedded  = File::Spec->catdir($lib, 'Artist E', 'Embedded Small');
	my $dir_disc1     = File::Spec->catdir($lib, 'Artist F', 'MultiDisc', 'Disc 1');
	my $dir_disc2     = File::Spec->catdir($lib, 'Artist F', 'MultiDisc', 'Disc 2');
	make_path($dir_missing, $dir_small, $dir_corrupt, $dir_ok, $dir_embedded, $dir_disc1, $dir_disc2);

	# Create audio files and covers
	my $t1 = File::Spec->catfile($dir_missing,  '01.flac'); write_bin($t1, 'audio');
	my $t2 = File::Spec->catfile($dir_small,    '01.flac'); write_bin($t2, 'audio');
	my $t3 = File::Spec->catfile($dir_corrupt,  '01.flac'); write_bin($t3, 'audio');
	my $t4 = File::Spec->catfile($dir_ok,       '01.flac'); write_bin($t4, 'audio');
	my $t5 = File::Spec->catfile($dir_embedded, '01.flac'); write_bin($t5, 'audio');
	my $t6a = File::Spec->catfile($dir_disc1,   '01.flac'); write_bin($t6a, 'audio');
	my $t6b = File::Spec->catfile($dir_disc2,   '01.flac'); write_bin($t6b, 'audio');

	my $small_cover   = File::Spec->catfile($dir_small,   'cover.jpg');  write_bin($small_cover,   make_jpeg(250, 250));
	my $corrupt_cover = File::Spec->catfile($dir_corrupt, 'cover.png');  write_bin($corrupt_cover, make_png(900, 900, omit_iend => 1));
	my $ok_cover      = File::Spec->catfile($dir_ok,      'folder.png'); write_bin($ok_cover,      make_png(1000, 1000));

	$Audio::Scan::EMBEDDED_BY_PATH{$t5} = make_jpeg(200, 200);

	%Slim::Schema::ALBUMS = (
		1 => { id => 1, title => 'Missing Album',  artist => 'Artist A', year => 2001, artwork => '',     musicbrainz_id => '' },
		2 => { id => 2, title => 'Small Album',    artist => 'Artist B', year => 2002, artwork => 'old2', musicbrainz_id => '' },
		3 => { id => 3, title => 'Corrupt Album',  artist => 'Artist C', year => 2003, artwork => 'old3', musicbrainz_id => '' },
		4 => { id => 4, title => 'Good Album',     artist => 'Artist D', year => 2004, artwork => 'old4', musicbrainz_id => '' },
		5 => { id => 5, title => 'Embedded Small', artist => 'Artist E', year => 2005, artwork => 'old5', musicbrainz_id => '' },
		6 => { id => 6, title => 'MultiDisc',      artist => 'Artist F', year => 2006, artwork => '',     musicbrainz_id => '' },
	);
	%Slim::Schema::TRACKS = (
		101 => { id => 101, album => 1, audio => 1, url => "file://$t1",  cover => '0',            coverid => '' },
		102 => { id => 102, album => 2, audio => 1, url => "file://$t2",  cover => $small_cover,   coverid => 'old2' },
		103 => { id => 103, album => 3, audio => 1, url => "file://$t3",  cover => $corrupt_cover, coverid => 'old3' },
		104 => { id => 104, album => 4, audio => 1, url => "file://$t4",  cover => $ok_cover,      coverid => 'old4' },
		105 => { id => 105, album => 5, audio => 1, url => "file://$t5",  cover => '12345',        coverid => 'old5' },
		106 => { id => 106, album => 6, audio => 1, url => "file://$t6a", cover => '0',            coverid => '' },
		107 => { id => 107, album => 6, audio => 1, url => "file://$t6b", cover => '0',            coverid => '' },
	);

	Plugins::CoverArtFixer::Plugin->initPlugin();
	ok(exists $Slim::Control::Request::DISPATCH{'coverartfixer scan'},   'registered coverartfixer scan CLI command');
	ok(exists $Slim::Control::Request::DISPATCH{'coverartfixer albums'}, 'registered coverartfixer albums CLI command');
	ok(exists $Slim::Control::Request::DISPATCH{'coverartfixer search'}, 'registered coverartfixer search CLI command');
	ok(exists $Slim::Control::Request::DISPATCH{'coverartfixer apply'},  'registered coverartfixer apply CLI command');

	# Start scan via CLI
	my $scan_req = Slim::Control::Request->new_mock(force => 1);
	$Slim::Control::Request::DISPATCH{'coverartfixer scan'}[3]->($scan_req);
	Slim::Utils::Timers::flush_all();

	# Verify status counts
	my $st_req = Slim::Control::Request->new_mock();
	$Slim::Control::Request::DISPATCH{'coverartfixer status'}[3]->($st_req);
	is($st_req->{results}{running},         0, 'scan finished');
	is($st_req->{results}{total},           6, 'scanned all 6 local albums');
	is($st_req->{results}{count_missing},   2, '2 missing albums (Missing + MultiDisc)');
	is($st_req->{results}{count_small},     2, '2 small albums (file 250x250 + embedded 200x200)');
	is($st_req->{results}{count_corrupted}, 1, '1 corrupted album (truncated PNG)');
	is($st_req->{results}{count_ok},        1, '1 ok album (1000x1000 PNG)');

	# Query corrupted albums via CLI
	my $corr_req = Slim::Control::Request->new_mock(filter => 'corrupted');
	$Slim::Control::Request::DISPATCH{'coverartfixer albums'}[3]->($corr_req);
	is($corr_req->{results}{total_matched}, 1, 'filter=corrupted returns 1 album');
	is($corr_req->{results}{albums_loop}[0]{id}, 3, 'corrupted album is ID 3');

	# Apply replacement 1200x1200 JPEG to the corrupted album (ID 3, had cover.png!)
	my $replacement_jpg = make_jpeg(1200, 1200);
	local $Slim::Networking::SimpleAsyncHTTP::HANDLER = sub {
		my ($url) = @_;
		return { ok => 1, content => $replacement_jpg } if $url =~ /replacement\.jpg$/;
		return { ok => 0, code => 404, error => 'Not found' };
	};

	@Slim::Utils::ArtworkCache::REMOVED = ();
	my $apply_req = Slim::Control::Request->new_mock(
		album_id  => 3,
		image_url => 'https://coverartarchive.org/release/abc/replacement.jpg',
	);
	$Slim::Control::Request::DISPATCH{'coverartfixer apply'}[3]->($apply_req);

	is($apply_req->{results}{ok}, 1, 'apply succeeded for corrupted album');
	is($apply_req->{results}{width}, 1200, 'saved cover width is 1200');
	is($apply_req->{results}{format}, 'jpeg', 'saved cover format is jpeg');
	is($apply_req->{results}{backup_count}, 1, 'backed up old corrupted cover.png');
	ok(-f File::Spec->catfile($dir_corrupt, 'cover.jpg'),     'wrote new cover.jpg');
	ok(-f File::Spec->catfile($dir_corrupt, 'cover.png.bak'), 'renamed old cover.png to cover.png.bak');
	ok(!-f File::Spec->catfile($dir_corrupt, 'cover.png'),    'removed old cover.png so LMS uses new cover.jpg');
	is($Slim::Schema::TRACKS{103}{cover}, File::Spec->catfile($dir_corrupt, 'cover.jpg'), 'updated tracks.cover in DB');
	isnt($Slim::Schema::ALBUMS{3}{artwork}, 'old3', 'updated albums.artwork to new coverid');
	is($Slim::Schema::ALBUMS{3}{artwork}, $Slim::Schema::TRACKS{103}{coverid}, 'albums.artwork matches tracks.coverid');
	ok((grep { $_ eq 'old3' } @Slim::Utils::ArtworkCache::REMOVED), 'purged old3 from ArtworkCache');
	is($apply_req->{results}{count_corrupted}, 0, 'corrupted count dropped to 0 live');
	is($apply_req->{results}{count_ok},        2, 'ok count incremented to 2 live');

	# Apply replacement cover to multi-disc album (ID 6) and verify both disc folders receive cover.jpg
	my $multi_req = Slim::Control::Request->new_mock(
		album_id  => 6,
		image_url => 'https://coverartarchive.org/release/abc/replacement.jpg',
	);
	$Slim::Control::Request::DISPATCH{'coverartfixer apply'}[3]->($multi_req);
	is($multi_req->{results}{ok}, 1, 'apply succeeded for multi-disc album');
	is($multi_req->{results}{saved_count}, 2, 'saved to both Disc 1 and Disc 2 folders');
	ok(-f File::Spec->catfile($dir_disc1, 'cover.jpg'), 'Disc 1 received cover.jpg');
	ok(-f File::Spec->catfile($dir_disc2, 'cover.jpg'), 'Disc 2 received cover.jpg');
};

# ---------------------------------------------------------------------------
# 4. Settings validation tests
# ---------------------------------------------------------------------------
subtest 'Settings handler clamps min_size and sanitizes cover_filename' => sub {
	my $settings = Plugins::CoverArtFixer::Settings->new();
	my $params = {
		saveSettings         => 1,
		pref_min_size        => 10,
		pref_storage_mode    => 'plugin_storage',
		pref_cover_filename  => '../../evil/My Cover.JPG',
		pref_backup_existing => 1,
		pref_all_disc_dirs   => 0,
		pref_prefer_size     => '1200',
	};
	$settings->handler(undef, $params);
	my $prefs = Slim::Utils::Prefs::preferences('plugin.coverartfixer');
	is($prefs->get('min_size'),       64,               'clamped too-small min_size to 64');
	is($prefs->get('storage_mode'),   'plugin_storage', 'saved valid storage_mode');
	is($prefs->get('cover_filename'), 'My_Cover',       'stripped traversal & extension from cover_filename');
	is($prefs->get('prefer_size'),    '1200',           'saved valid prefer_size');
	is($prefs->get('all_disc_dirs'),  0,                'saved unchecked boolean as 0');
};

# ---------------------------------------------------------------------------
# 5. Read-only library storage mode & rescan persistence tests
# ---------------------------------------------------------------------------
subtest 'Read-only library storage mode fallback and rescan reapply' => sub {
	my $prefs_root = tempdir(CLEANUP => 1);
	local $Slim::Utils::OSDetect::PREFS_DIR = $prefs_root;

	my $lib    = tempdir(CLEANUP => 1);
	my $ro_dir = File::Spec->catdir($lib, 'Doe Maar', 'Doe De Dub');
	make_path($ro_dir);
	my $ro_track = File::Spec->catfile($ro_dir, '01.flac');
	write_bin($ro_track, 'audio');

	# Make album directory read-only
	chmod 0555, $ro_dir;

	%Slim::Schema::ALBUMS = (
		10 => { id => 10, title => 'Doe De Dub', artist => 'Doe Maar', year => 1982, artwork => 'bad10', musicbrainz_id => '' },
	);
	%Slim::Schema::TRACKS = (
		201 => { id => 201, album => 10, audio => 1, url => "file://$ro_track", cover => '999', coverid => 'bad10' },
	);

	my $prefs = Slim::Utils::Prefs::preferences('plugin.coverartfixer');
	$prefs->set('stored_covers', {});
	$prefs->set('min_size', 500);

	my $jpg = make_jpeg(1000, 1000);
	my $info = Plugins::CoverArtFixer::ImageInspector::inspect_bytes(\$jpg, min_size => 1, deep_check => 0);

	# Strict album_folder mode must fail with helpful username message on read-only dir
	my $strict_res = Plugins::CoverArtFixer::CoverSaver::save_cover(
		album_id     => 10,
		bytes_ref    => \$jpg,
		image_info   => $info,
		storage_mode => 'album_folder',
	);
	is($strict_res->{ok}, 0, 'album_folder mode rejects read-only folder');
	like($strict_res->{error}, qr/running as '/i, 'error includes OS username hint');

	# Auto mode must automatically fall back to LMS plugin storage
	my $auto_res = Plugins::CoverArtFixer::CoverSaver::save_cover(
		album_id     => 10,
		bytes_ref    => \$jpg,
		image_info   => $info,
		storage_mode => 'auto',
	);
	is($auto_res->{ok},            1,                'auto mode succeeded on read-only dir');
	is($auto_res->{storage_used},  'plugin_storage', 'auto mode used plugin_storage');
	is($auto_res->{fallback_used}, 1,                'reported fallback_used=1');
	ok(-f $auto_res->{primary_path}, 'stored cover exists in LMS prefs storage');
	is(Plugins::CoverArtFixer::CoverSaver::count_stored_covers(), 1, 'stored_covers_count is 1');

	# Scanner should now report album 10 as ok with source=lms_storage
	my $rec = Plugins::CoverArtFixer::Scanner::inspect_album_by_id(10);
	is($rec->{status}, 'ok',          'Scanner sees stored cover as ok');
	is($rec->{source}, 'lms_storage', 'Scanner reports source=lms_storage');

	# Simulate a full Clear & Rescan: album gets a brand-new ID (99) and artwork resets
	%Slim::Schema::ALBUMS = (
		99 => { id => 99, title => 'Doe De Dub', artist => 'Doe Maar', year => 1982, artwork => 'bad99', musicbrainz_id => '' },
	);
	%Slim::Schema::TRACKS = (
		501 => { id => 501, album => 99, audio => 1, url => "file://$ro_track", cover => '999', coverid => 'bad99' },
	);

	Plugins::CoverArtFixer::Plugin::onRescanDone();
	Slim::Utils::Timers::flush_all();

	is($Slim::Schema::TRACKS{501}{cover}, $auto_res->{primary_path}, 'rescan hook re-attached stored cover to new album ID 99');
	isnt($Slim::Schema::ALBUMS{99}{artwork}, 'bad99', 'rescan hook updated albums.artwork');
	is($Slim::Schema::ALBUMS{99}{artwork}, $Slim::Schema::TRACKS{501}{coverid}, 'albums.artwork matches re-applied coverid');

	# Restore permissions so tempdir cleanup can remove $ro_dir
	chmod 0755, $ro_dir;
};

# ---------------------------------------------------------------------------
# 6. Album context menu (Slim::Menu::AlbumInfo) tests
# ---------------------------------------------------------------------------
subtest 'AlbumInfo context menu exposes search, Web UI link, and in-menu apply' => sub {
	ok(exists $Slim::Menu::AlbumInfo::PROVIDERS{coverartfixer}, 'registered coverartfixer AlbumInfo provider');

	my $prefs_root = tempdir(CLEANUP => 1);
	local $Slim::Utils::OSDetect::PREFS_DIR = $prefs_root;

	my $lib = tempdir(CLEANUP => 1);
	my $dir = File::Spec->catdir($lib, 'Miles Davis', 'Kind of Blue');
	make_path($dir);
	my $track = File::Spec->catfile($dir, '01.flac');
	write_bin($track, 'audio');

	%Slim::Schema::ALBUMS = (
		42 => { id => 42, title => 'Kind of Blue', artist => 'Miles Davis', year => 1959, artwork => '', musicbrainz_id => '' },
	);
	%Slim::Schema::TRACKS = (
		301 => { id => 301, album => 42, audio => 1, url => "file://$track", cover => '0', coverid => '' },
	);

	my $mock_contrib = bless { name => 'Miles Davis' }, 'MockContrib';
	my $mock_album   = bless { id => 42, title => 'Kind of Blue', contributor => $mock_contrib }, 'MockAlbum';
	my $remote_album = bless { id => 999, title => 'Remote Only', contributor => $mock_contrib }, 'MockAlbum';

	{
		package MockContrib;
		sub name { $_[0]->{name} }
		package MockAlbum;
		sub id             { $_[0]->{id} }
		sub title          { $_[0]->{title} }
		sub contributor    { $_[0]->{contributor} }
		sub musicbrainz_id { '' }
	}

	is(Plugins::CoverArtFixer::Plugin::albumInfoHandler(undef, undef, $remote_album), undef, 'omits menu on non-local album');

	my $menu_item = Plugins::CoverArtFixer::Plugin::albumInfoHandler(undef, undef, $mock_album);
	ok($menu_item && $menu_item->{type} eq 'link', 'returns link item for local album');
	is($menu_item->{passthrough}[0]{album_id}, 42, 'passes album_id=42 in passthrough');

	my $mbid = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
	my $valid_jpg = make_jpeg(1000, 1000);
	local $Slim::Networking::SimpleAsyncHTTP::HANDLER = sub {
		my ($url) = @_;
		if ($url =~ m{musicbrainz\.org/ws/2/release/\?}) {
			return {
				ok      => 1,
				content => encode_json({
					releases => [ {
						id                  => $mbid,
						title               => 'Kind of Blue',
						status              => 'Official',
						date                => '1959',
						country             => 'US',
						score               => 100,
						'artist-credit'     => [ { name => 'Miles Davis' } ],
						media               => [ { format => 'CD' } ],
						'cover-art-archive' => { front => JSON::PP::true, artwork => JSON::PP::true },
					} ],
				}),
			};
		}
		if ($url =~ m{coverartarchive\.org/release/\Q$mbid\E$}) {
			return {
				ok      => 1,
				content => encode_json({
					images => [ {
						id         => '777',
						front      => JSON::PP::true,
						approved   => JSON::PP::true,
						types      => ['Front'],
						image      => "https://coverartarchive.org/release/$mbid/777.jpg",
						thumbnails => { '500' => "https://coverartarchive.org/release/$mbid/777-500.jpg" },
					} ],
				}),
			};
		}
		if ($url =~ m{777\.jpg$}) {
			return { ok => 1, content => $valid_jpg };
		}
		return { ok => 0, code => 404, error => 'Not found' };
	};

	# Invoke submenu callback
	Plugins::CoverArtFixer::MusicBrainz::reset_rate_limit();
	my $submenu_res;
	$menu_item->{url}->(undef, sub { $submenu_res = shift }, {}, @{ $menu_item->{passthrough} });
	Slim::Utils::Timers::flush_all();

	ok($submenu_res && ref($submenu_res->{items}) eq 'ARRAY', 'context submenu returned items');
	like($submenu_res->{items}[0]{weblink}, qr{/plugins/CoverArtFixer/index\.html\?album_id=42$}, 'first item links directly to Web UI for album 42');
	like($submenu_res->{items}[1]{name}, qr/Current cover: Missing/i, 'second item shows current cover status');

	my $cand_item = $submenu_res->{items}[2];
	ok($cand_item && $cand_item->{image} =~ /777-500\.jpg/, 'third item shows MusicBrainz cover candidate thumbnail');

	# Click the candidate directly in the context menu to apply cover
	my $prefs = Slim::Utils::Prefs::preferences('plugin.coverartfixer');
	$prefs->set('storage_mode',   'auto');
	$prefs->set('cover_filename', 'cover');
	my $apply_res;
	$cand_item->{url}->(undef, sub { $apply_res = shift }, {}, @{ $cand_item->{passthrough} });

	like($apply_res->{items}[0]{name}, qr/Saved 1000x1000 JPEG/i, 'in-menu selection downloaded and saved cover');
	ok(-f File::Spec->catfile($dir, 'cover.jpg'), 'in-menu apply saved cover.jpg to album folder');
};

done_testing();
