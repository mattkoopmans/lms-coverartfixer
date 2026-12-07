package Plugins::CoverArtFixer::ImageInspector;

# Inspects standalone image files and embedded cover-art blobs to classify
# artwork as missing, corrupted, small, or ok.
#
# Uses pure-Perl structural header/container parsing for JPEG, PNG, GIF, WebP,
# and BMP, plus optional deep decode validation via LMS's bundled Image::Scale
# (when available) to catch corrupted compressed scanlines that have intact
# headers.

use strict;
use warnings;

use constant DEFAULT_MIN_SIZE => 500;
use constant MAX_IMAGE_BYTES  => 50 * 1024 * 1024; # 50 MiB safety guard

my $HAS_IMAGE_SCALE;

sub _has_image_scale {
	return $HAS_IMAGE_SCALE if defined $HAS_IMAGE_SCALE;
	$HAS_IMAGE_SCALE = eval { require Image::Scale; 1 } ? 1 : 0;
	return $HAS_IMAGE_SCALE;
}

# Inspect a standalone image file on disk.
# Returns a hashref:
#   {
#     status    => 'missing' | 'corrupted' | 'small' | 'ok',
#     valid     => 0 | 1,
#     width     => int | undef,
#     height    => int | undef,
#     format    => 'jpeg' | 'png' | 'gif' | 'webp' | 'bmp' | undef,
#     ext       => 'jpg' | 'png' | 'gif' | 'webp' | 'bmp' | undef,
#     mime      => 'image/jpeg' | ...,
#     file_size => int,
#     reason    => 'Human readable explanation',
#   }
sub inspect_file {
	my ($path, %opts) = @_;
	my $min_size   = defined $opts{min_size}   ? $opts{min_size}   : DEFAULT_MIN_SIZE;
	my $deep_check = defined $opts{deep_check} ? $opts{deep_check} : 1;

	if (!defined $path || $path eq '' || !-e $path) {
		return {
			status    => 'missing',
			valid     => 0,
			file_size => 0,
			reason    => 'Cover file does not exist',
		};
	}

	if (-d $path) {
		return {
			status    => 'corrupted',
			valid     => 0,
			file_size => 0,
			reason    => 'Cover path is a directory, not an image file',
		};
	}

	my $size = -s $path;
	if (!defined $size || $size == 0) {
		return {
			status    => 'corrupted',
			valid     => 0,
			file_size => 0,
			reason    => 'Cover file is empty (0 bytes)',
		};
	}

	if ($size > MAX_IMAGE_BYTES) {
		return {
			status    => 'corrupted',
			valid     => 0,
			file_size => $size,
			reason    => sprintf('Cover file is abnormally large (%.1f MB)', $size / (1024 * 1024)),
		};
	}

	my $fh;
	if (!open $fh, '<:raw', $path) {
		return {
			status    => 'corrupted',
			valid     => 0,
			file_size => $size,
			reason    => "Cannot open cover file: $!",
		};
	}

	local $/;
	my $bytes = <$fh>;
	close $fh;

	if (!defined $bytes || length($bytes) == 0) {
		return {
			status    => 'corrupted',
			valid     => 0,
			file_size => $size,
			reason    => 'Cover file could not be read',
		};
	}

	return inspect_bytes(\$bytes,
		min_size   => $min_size,
		deep_check => $deep_check,
		file_path  => $path,
	);
}

# Inspect raw image bytes (either scalar or scalar ref).
sub inspect_bytes {
	my ($data_or_ref, %opts) = @_;
	my $min_size   = defined $opts{min_size}   ? $opts{min_size}   : DEFAULT_MIN_SIZE;
	my $deep_check = defined $opts{deep_check} ? $opts{deep_check} : 1;

	my $ref = ref($data_or_ref) eq 'SCALAR' ? $data_or_ref : \$data_or_ref;
	my $len = defined $$ref ? length($$ref) : 0;

	if ($len == 0) {
		return {
			status    => 'corrupted',
			valid     => 0,
			file_size => 0,
			reason    => 'Empty image data (0 bytes)',
		};
	}

	if ($len < 12) {
		return {
			status    => 'corrupted',
			valid     => 0,
			file_size => $len,
			reason    => "Truncated image data ($len bytes)",
		};
	}

	my $head = substr($$ref, 0, 12);
	my $parsed;

	if (substr($head, 0, 2) eq "\xFF\xD8") {
		$parsed = _parse_jpeg($ref, $len);
	}
	elsif (substr($head, 0, 8) eq "\x89PNG\r\n\x1A\n") {
		$parsed = _parse_png($ref, $len);
	}
	elsif (substr($head, 0, 6) eq 'GIF87a' || substr($head, 0, 6) eq 'GIF89a') {
		$parsed = _parse_gif($ref, $len);
	}
	elsif (substr($head, 0, 4) eq 'RIFF' && substr($head, 8, 4) eq 'WEBP') {
		$parsed = _parse_webp($ref, $len);
	}
	elsif (substr($head, 0, 2) eq 'BM') {
		$parsed = _parse_bmp($ref, $len);
	}
	else {
		my $hint = _detect_non_image_hint($ref);
		return {
			status    => 'corrupted',
			valid     => 0,
			file_size => $len,
			reason    => $hint ? "Invalid image format ($hint)" : 'Unrecognized or corrupted image header',
		};
	}

	if (!$parsed->{valid}) {
		return {
			status    => 'corrupted',
			valid     => 0,
			format    => $parsed->{format},
			ext       => $parsed->{ext},
			mime      => $parsed->{mime},
			width     => $parsed->{width},
			height    => $parsed->{height},
			file_size => $len,
			reason    => $parsed->{reason} || 'Corrupted image structure',
		};
	}

	my ($w, $h) = ($parsed->{width}, $parsed->{height});
	if (!$w || !$h || $w <= 0 || $h <= 0 || $w > 32768 || $h > 32768) {
		return {
			status    => 'corrupted',
			valid     => 0,
			format    => $parsed->{format},
			ext       => $parsed->{ext},
			mime      => $parsed->{mime},
			file_size => $len,
			reason    => 'Invalid image dimensions',
		};
	}

	# Optional deep decode validation using LMS's Image::Scale to catch broken
	# compressed scanlines (e.g. truncated Huffman/zlib streams) that LMS itself
	# would fail to resize. Skip WebP because older Image::Scale builds only
	# support JPEG, PNG, GIF, BMP.
	if ($deep_check && $parsed->{format} ne 'webp' && _has_image_scale()) {
		my $err = _deep_check_image_scale($ref);
		if (defined $err) {
			return {
				status    => 'corrupted',
				valid     => 0,
				format    => $parsed->{format},
				ext       => $parsed->{ext},
				mime      => $parsed->{mime},
				width     => $w,
				height    => $h,
				file_size => $len,
				reason    => $err,
			};
		}
	}

	if ($w < $min_size || $h < $min_size) {
		return {
			status    => 'small',
			valid     => 1,
			format    => $parsed->{format},
			ext       => $parsed->{ext},
			mime      => $parsed->{mime},
			width     => $w,
			height    => $h,
			file_size => $len,
			reason    => sprintf('%dx%d px (smaller than %d px minimum)', $w, $h, $min_size),
		};
	}

	return {
		status    => 'ok',
		valid     => 1,
		format    => $parsed->{format},
		ext       => $parsed->{ext},
		mime      => $parsed->{mime},
		width     => $w,
		height    => $h,
		file_size => $len,
		reason    => sprintf('%dx%d px %s', $w, $h, uc($parsed->{format})),
	};
}

sub _detect_non_image_hint {
	my ($ref) = @_;
	my $sample = substr($$ref, 0, 128);
	return 'looks like HTML/XML text' if $sample =~ /^\s*<(?:!doctype|html|head|body|\?xml)/i;
	return 'looks like JSON text'     if $sample =~ /^\s*[\{\[]/;
	return 'all zero bytes'           if $sample =~ /^\x00+$/;
	return undef;
}

# Parse JPEG segments to extract dimensions and detect truncation/corruption.
sub _parse_jpeg {
	my ($ref, $len) = @_;
	my $pos = 2; # skip SOI (FF D8)
	my ($width, $height);
	my $saw_sos = 0;

	while ($pos < $len) {
		# Skip padding/fill bytes until 0xFF marker prefix
		if (ord(substr($$ref, $pos, 1)) != 0xFF) {
			return {
				valid  => 0,
				format => 'jpeg',
				ext    => 'jpg',
				mime   => 'image/jpeg',
				reason => 'Corrupted JPEG: unexpected byte outside marker segment',
			};
		}

		while ($pos < $len && ord(substr($$ref, $pos, 1)) == 0xFF) {
			$pos++;
		}
		last if $pos >= $len;

		my $marker = ord(substr($$ref, $pos, 1));
		$pos++;

		# Standalone markers without length
		next if $marker == 0x00 || $marker == 0x01 || ($marker >= 0xD0 && $marker <= 0xD7);

		# EOI before SOS means no image scan data
		if ($marker == 0xD9) {
			last;
		}

		# All other markers have a 2-byte big-endian length (including the 2 length bytes)
		if ($pos + 2 > $len) {
			return {
				valid  => 0,
				format => 'jpeg',
				ext    => 'jpg',
				mime   => 'image/jpeg',
				reason => 'Corrupted JPEG: truncated marker length',
			};
		}

		my $seg_len = unpack('n', substr($$ref, $pos, 2));
		if ($seg_len < 2 || $pos + $seg_len > $len) {
			return {
				valid  => 0,
				format => 'jpeg',
				ext    => 'jpg',
				mime   => 'image/jpeg',
				reason => 'Corrupted JPEG: segment truncated past end of file',
			};
		}

		# SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15 carry image dimensions
		if (
			($marker >= 0xC0 && $marker <= 0xC3)
			|| ($marker >= 0xC5 && $marker <= 0xC7)
			|| ($marker >= 0xC9 && $marker <= 0xCB)
			|| ($marker >= 0xCD && $marker <= 0xCF)
		) {
			if ($seg_len < 7) {
				return {
					valid  => 0,
					format => 'jpeg',
					ext    => 'jpg',
					mime   => 'image/jpeg',
					reason => 'Corrupted JPEG: truncated SOF header',
				};
			}
			($height, $width) = unpack('nn', substr($$ref, $pos + 3, 4));
		}

		# Start of Scan (SOS) -> entropy-coded image data follows until EOI (FF D9)
		if ($marker == 0xDA) {
			$saw_sos = 1;
			$pos += $seg_len;
			last;
		}

		$pos += $seg_len;
	}

	if (!defined $width || !defined $height || $width == 0 || $height == 0) {
		return {
			valid  => 0,
			format => 'jpeg',
			ext    => 'jpg',
			mime   => 'image/jpeg',
			reason => 'Corrupted JPEG: missing frame dimensions (SOF)',
		};
	}

	if (!$saw_sos || $pos >= $len) {
		return {
			valid  => 0,
			format => 'jpeg',
			ext    => 'jpg',
			mime   => 'image/jpeg',
			width  => $width,
			height => $height,
			reason => 'Corrupted JPEG: missing image scan data',
		};
	}

	# Verify EOI marker (FF D9) appears near end of file (allow trailing padding/metadata)
	my $tail_start = $len > 64 ? $len - 64 : $pos;
	my $tail = substr($$ref, $tail_start);
	if (index($tail, "\xFF\xD9") < 0 && index($$ref, "\xFF\xD9", $pos) < 0) {
		return {
			valid  => 0,
			format => 'jpeg',
			ext    => 'jpg',
			mime   => 'image/jpeg',
			width  => $width,
			height => $height,
			reason => 'Corrupted JPEG: truncated file (missing EOI marker)',
		};
	}

	return {
		valid  => 1,
		format => 'jpeg',
		ext    => 'jpg',
		mime   => 'image/jpeg',
		width  => $width,
		height => $height,
	};
}

# Parse PNG chunks to validate IHDR, chunk lengths, IDAT, and IEND.
sub _parse_png {
	my ($ref, $len) = @_;
	if ($len < 33) {
		return {
			valid  => 0,
			format => 'png',
			ext    => 'png',
			mime   => 'image/png',
			reason => 'Corrupted PNG: file too short',
		};
	}

	my $pos = 8; # skip 8-byte signature
	my ($width, $height);
	my ($saw_ihdr, $saw_idat, $saw_iend) = (0, 0, 0);

	while ($pos + 12 <= $len) {
		my ($chunk_len, $chunk_type) = unpack('Na4', substr($$ref, $pos, 8));
		if ($pos + 12 + $chunk_len > $len) {
			return {
				valid  => 0,
				format => 'png',
				ext    => 'png',
				mime   => 'image/png',
				width  => $width,
				height => $height,
				reason => "Corrupted PNG: truncated $chunk_type chunk",
			};
		}

		if ($chunk_type eq 'IHDR') {
			if ($chunk_len < 13) {
				return {
					valid  => 0,
					format => 'png',
					ext    => 'png',
					mime   => 'image/png',
					reason => 'Corrupted PNG: invalid IHDR length',
				};
			}
			($width, $height) = unpack('NN', substr($$ref, $pos + 8, 8));
			$saw_ihdr = 1;
		}
		elsif ($chunk_type eq 'IDAT') {
			$saw_idat = 1;
		}
		elsif ($chunk_type eq 'IEND') {
			$saw_iend = 1;
			last;
		}

		$pos += 12 + $chunk_len;
	}

	if (!$saw_ihdr || !$width || !$height) {
		return {
			valid  => 0,
			format => 'png',
			ext    => 'png',
			mime   => 'image/png',
			reason => 'Corrupted PNG: missing valid IHDR header',
		};
	}

	if (!$saw_idat) {
		return {
			valid  => 0,
			format => 'png',
			ext    => 'png',
			mime   => 'image/png',
			width  => $width,
			height => $height,
			reason => 'Corrupted PNG: missing image data (IDAT)',
		};
	}

	if (!$saw_iend) {
		return {
			valid  => 0,
			format => 'png',
			ext    => 'png',
			mime   => 'image/png',
			width  => $width,
			height => $height,
			reason => 'Corrupted PNG: truncated file (missing IEND chunk)',
		};
	}

	return {
		valid  => 1,
		format => 'png',
		ext    => 'png',
		mime   => 'image/png',
		width  => $width,
		height => $height,
	};
}

# Parse GIF header and check trailer.
sub _parse_gif {
	my ($ref, $len) = @_;
	if ($len < 14) {
		return {
			valid  => 0,
			format => 'gif',
			ext    => 'gif',
			mime   => 'image/gif',
			reason => 'Corrupted GIF: file too short',
		};
	}

	my ($width, $height) = unpack('vv', substr($$ref, 6, 4));
	if (!$width || !$height) {
		return {
			valid  => 0,
			format => 'gif',
			ext    => 'gif',
			mime   => 'image/gif',
			reason => 'Corrupted GIF: invalid dimensions',
		};
	}

	# GIF files end with trailer byte 0x3B (allow trailing null padding)
	my $tail = substr($$ref, $len > 16 ? $len - 16 : 10);
	if (index($tail, "\x3B") < 0) {
		return {
			valid  => 0,
			format => 'gif',
			ext    => 'gif',
			mime   => 'image/gif',
			width  => $width,
			height => $height,
			reason => 'Corrupted GIF: truncated file (missing trailer)',
		};
	}

	return {
		valid  => 1,
		format => 'gif',
		ext    => 'gif',
		mime   => 'image/gif',
		width  => $width,
		height => $height,
	};
}

# Parse WebP (VP8, VP8L, VP8X).
sub _parse_webp {
	my ($ref, $len) = @_;
	if ($len < 30) {
		return {
			valid  => 0,
			format => 'webp',
			ext    => 'webp',
			mime   => 'image/webp',
			reason => 'Corrupted WebP: file too short',
		};
	}

	my $riff_size = unpack('V', substr($$ref, 4, 4));
	if ($riff_size + 8 > $len + 1) {
		return {
			valid  => 0,
			format => 'webp',
			ext    => 'webp',
			mime   => 'image/webp',
			reason => 'Corrupted WebP: truncated RIFF container',
		};
	}

	my $chunk = substr($$ref, 12, 4);
	my ($width, $height);

	if ($chunk eq 'VP8 ' && $len >= 30) {
		# Lossy VP8 bitstream frame header starts at offset 20; sync code 9D 01 2A at 23..25
		if (substr($$ref, 23, 3) ne "\x9D\x01\x2A") {
			return {
				valid  => 0,
				format => 'webp',
				ext    => 'webp',
				mime   => 'image/webp',
				reason => 'Corrupted WebP: invalid VP8 frame sync code',
			};
		}
		my ($w_raw, $h_raw) = unpack('vv', substr($$ref, 26, 4));
		$width  = $w_raw & 0x3FFF;
		$height = $h_raw & 0x3FFF;
	}
	elsif ($chunk eq 'VP8L' && $len >= 25) {
		if (ord(substr($$ref, 20, 1)) != 0x2F) {
			return {
				valid  => 0,
				format => 'webp',
				ext    => 'webp',
				mime   => 'image/webp',
				reason => 'Corrupted WebP: invalid VP8L signature',
			};
		}
		my $bits = unpack('V', substr($$ref, 21, 4));
		$width  = ($bits & 0x3FFF) + 1;
		$height = (($bits >> 14) & 0x3FFF) + 1;
	}
	elsif ($chunk eq 'VP8X' && $len >= 30) {
		my @b = unpack('C6', substr($$ref, 24, 6));
		$width  = ($b[0] | ($b[1] << 8) | ($b[2] << 16)) + 1;
		$height = ($b[3] | ($b[4] << 8) | ($b[5] << 16)) + 1;
	}
	else {
		return {
			valid  => 0,
			format => 'webp',
			ext    => 'webp',
			mime   => 'image/webp',
			reason => 'Corrupted WebP: unsupported or malformed chunk',
		};
	}

	return {
		valid  => 1,
		format => 'webp',
		ext    => 'webp',
		mime   => 'image/webp',
		width  => $width,
		height => $height,
	};
}

# Parse BMP header and check size.
sub _parse_bmp {
	my ($ref, $len) = @_;
	if ($len < 26) {
		return {
			valid  => 0,
			format => 'bmp',
			ext    => 'bmp',
			mime   => 'image/bmp',
			reason => 'Corrupted BMP: file too short',
		};
	}

	my ($declared_size, $dib_size) = unpack('V x4 x4 V', substr($$ref, 2, 16));
	if ($declared_size && $declared_size > $len) {
		return {
			valid  => 0,
			format => 'bmp',
			ext    => 'bmp',
			mime   => 'image/bmp',
			reason => 'Corrupted BMP: file truncated relative to header size',
		};
	}

	my ($width, $height);
	if ($dib_size == 12) {
		($width, $height) = unpack('vv', substr($$ref, 18, 4));
	}
	elsif ($dib_size >= 40 && $len >= 26) {
		($width, $height) = unpack('ll', substr($$ref, 18, 8));
		$height = abs($height);
	}
	else {
		return {
			valid  => 0,
			format => 'bmp',
			ext    => 'bmp',
			mime   => 'image/bmp',
			reason => 'Corrupted BMP: unsupported DIB header',
		};
	}

	return {
		valid  => 1,
		format => 'bmp',
		ext    => 'bmp',
		mime   => 'image/bmp',
		width  => $width,
		height => $height,
	};
}

# Validate image decode through LMS's bundled Image::Scale when available.
sub _deep_check_image_scale {
	my ($ref) = @_;

	my $warn_msg;
	my $ok = eval {
		local $SIG{__WARN__} = sub {
			my $msg = join('', @_);
			if ($msg =~ /corrupt|premature|error|invalid|truncated|bad/i) {
				$warn_msg ||= $msg;
			}
		};

		my $img = Image::Scale->new($ref);
		if (!$img) {
			$warn_msg = 'Image::Scale failed to open image';
			return 0;
		}

		my $w = $img->width;
		my $h = $img->height;
		if (!$w || !$h) {
			$warn_msg = 'Image::Scale reported invalid image dimensions';
			return 0;
		}

		# Force an actual pixel decode via a tiny resize
		$img->resize_gd_fixed_point({ width => 16, height => 16, keep_aspect => 1 });
		my $out = $img->as_jpeg(60);
		if (!defined $out || length($out) == 0) {
			$warn_msg = 'Image::Scale failed to decode image pixels';
			return 0;
		}
		return 1;
	};

	if (!$ok || defined $warn_msg) {
		my $err = $warn_msg || $@ || 'Image decode failed';
		$err =~ s/\s+$//;
		return "Corrupted image: $err";
	}

	return undef;
}

1;
