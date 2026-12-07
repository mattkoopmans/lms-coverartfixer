package Plugins::CoverArtFixer::Settings;

# Server-wide settings page (Settings > Advanced > Cover Art Fixer).

use strict;
use warnings;

use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;
use Slim::Web::HTTP::CSRF;

use Plugins::CoverArtFixer::CoverSaver;
use Plugins::CoverArtFixer::Scanner;

my $prefs = preferences('plugin.coverartfixer');

sub name {
	return Slim::Web::HTTP::CSRF->protectName('PLUGIN_COVER_ART_FIXER_SETTINGS');
}

sub page {
	return Slim::Web::HTTP::CSRF->protectURI('plugins/CoverArtFixer/settings/basic.html');
}

sub prefs {
	return ($prefs, qw(
		min_size
		storage_mode
		cover_filename
		backup_existing
		all_disc_dirs
		prefer_size
	));
}

sub handler {
	my ($class, $client, $params) = @_;

	if ($params->{saveSettings}) {
		# Clamp minimum cover dimension to a sensible range (64..4096 px)
		my $min_size = $params->{pref_min_size};
		if (!defined $min_size || $min_size !~ /^\d+$/) {
			$params->{pref_min_size} = 500;
		} else {
			$min_size = 64   if $min_size < 64;
			$min_size = 4096 if $min_size > 4096;
			$params->{pref_min_size} = $min_size;
		}

		# Storage mode (auto | album_folder | plugin_storage)
		$params->{pref_storage_mode} =
			Plugins::CoverArtFixer::CoverSaver::normalize_storage_mode($params->{pref_storage_mode});

		# Sanitize saved cover base filename
		$params->{pref_cover_filename} =
			Plugins::CoverArtFixer::CoverSaver::sanitize_base_filename($params->{pref_cover_filename});

		# Checkbox booleans (unchecked checkboxes aren't submitted in HTML forms)
		$params->{pref_backup_existing} = $params->{pref_backup_existing} ? 1 : 0;
		$params->{pref_all_disc_dirs}   = $params->{pref_all_disc_dirs}   ? 1 : 0;

		# Preferred download resolution
		my $ps = $params->{pref_prefer_size} // 'full';
		$params->{pref_prefer_size} = ($ps eq '1200' || $ps eq '500') ? $ps : 'full';
	}

	my $status = Plugins::CoverArtFixer::Scanner::get_status();
	$params->{scan_status}         = $status;
	$params->{stored_covers_count} = Plugins::CoverArtFixer::CoverSaver::count_stored_covers();
	$params->{plugin_storage_dir}  = Plugins::CoverArtFixer::CoverSaver::get_plugin_storage_dir();

	return $class->SUPER::handler($client, $params);
}

1;
