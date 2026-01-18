#!/usr/bin/env perl
use strict;
use warnings;

use File::Spec;
use File::Path qw(make_path remove_tree);
use Cwd qw(abs_path);
use JSON::PP qw(encode_json);
use Time::HiRes qw(time);

# -----------------------------
# CONFIG YOU MAY EDIT
# -----------------------------
my $mkcppproj = abs_path("./mkcppproj.pl");   # path to your generator
my $out_root  = abs_path("./generated");     # where projects are created
my $do_ctest  = 0;                           # set to 1 if you want to run ctest after build

# If you want to use Ninja, set env var: CMAKE_GENERATOR=Ninja
my $generator = $ENV{CMAKE_GENERATOR} // "";

# Parallel build (optional)
my $parallel  = $ENV{CMAKE_BUILD_PARALLEL_LEVEL} // 0;

# -----------------------------
# PROJECT RUNS (EDIT THIS LIST)
# Each entry: name + argv array passed to mkcppproj.pl
# -----------------------------
my @runs = (
  {
    name => "proj_combined",
    argv => [ "proj_combined", "--out", $out_root, 
      "--dep", "https://github.com/adishavit/argh", "--tag", "master",
      "--dep", "https://github.com/nlohmann/json", "--tag", "v3.11.3", 
      "--dep", "https://github.com/gabime/spdlog", "--tag", "v1.17.0"],
  },
#   {
#     name => "proj_json",
#     argv => [ "proj_json", "--out", $out_root, "--dep", "https://github.com/nlohmann/json", "--tag", "v3.11.3" ],
#   },
#   {
#     name => "proj_fmt",
#     argv => [ "proj_fmt", "--out", $out_root, "--dep", "https://github.com/fmtlib/fmt", "--tag", "10.2.1" ],
#   },
#   {
#     name => "proj_pcre2",
#     argv => [ "proj_pcre2", "--out", $out_root, "--dep", "https://github.com/PCRE2Project/pcre2", "main" ],
#   },
#   {
#     name => "proj_cpp-httplib",
#     argv => [ "proj_cpp-httplib", "--out", $out_root, "--dep", "https://github.com/yhirose/cpp-httplib", "main" ],
#   }, 
#   {
#     name => "proj_xhanalib",
#     argv => [ "proj_xhanalib", "--out", $out_root, "--dep", "https://github.com/CharlesBunders/xhanalib", "main" ],
#   },
#   {
#     name => "proj_mp-units",
#     argv => [ "proj_mp-units", "--out", $out_root, "--dep", "https://github.com/mpusz/mp-units", "main" ],
#   }, 
#   {
#     name => "proj_raylib-cpp",
#     argv => [ "proj_raylib-cpp", "--out", $out_root, "--dep", "https://github.com/RobLoach/raylib-cpp", "main" ],
#   },
#   {
#     name => "proj_argh",
#     argv => [ "proj_argh", "--out", $out_root, "--dep", "https://github.com/adishavit/argh", "main" ],
#   },
#   {
#     name => "proj_bitflags",
#     argv => [ "proj_bitflags", "--out", $out_root, "--dep", "https://github.com/m-peko/bitflags", "main" ],
#   },
# https://github.com/skypjack/entt
# https://github.com/gabime/spdlog
# https://github.com/Neargye/magic_enum
# https://github.com/p-ranav/csv2
# https://github.com/zeux/pugixml
  # Add more entries here...
);

# -----------------------------
# Helpers
# -----------------------------
sub iso_utc {
  my @t = gmtime();
  return sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", $t[5]+1900, $t[4]+1, $t[3], $t[2], $t[1], $t[0]);
}

sub run_cmd_to_log {
  my (%opt) = @_;
  my $cwd     = $opt{cwd}     // ".";
  my $logfile = $opt{logfile} // die "logfile required";
  my $cmdref  = $opt{cmdref}  // die "cmdref required";

  make_path(File::Spec->catdir((File::Spec->splitpath($logfile))[1] || ".")); # ensure parent exists

  open my $logfh, ">", $logfile or die "Cannot write $logfile: $!";
  print $logfh "TIME_UTC: " . iso_utc() . "\n";
  print $logfh "CWD: $cwd\n";
  print $logfh "CMD: " . join(" ", @$cmdref) . "\n\n";

  my $pid = fork();
  die "fork() failed: $!" unless defined $pid;

  if ($pid == 0) {
    chdir $cwd or do { print $logfh "ERROR: chdir failed: $!\n"; exit 127; };
    open STDOUT, ">&", $logfh or exit 127;
    open STDERR, ">&", $logfh or exit 127;
    exec @$cmdref;
    exit 127;
  }

  waitpid($pid, 0);
  my $exit = $? >> 8;
  print $logfh "\nEXIT_CODE: $exit\n";
  close $logfh;
  return $exit;
}

sub write_text {
  my ($path, $text) = @_;
  open my $fh, ">", $path or die "Cannot write $path: $!";
  print $fh $text;
  close $fh;
}

# -----------------------------
# Main
# -----------------------------
die "mkcppproj.pl not found/executable at $mkcppproj\n" unless -f $mkcppproj;

make_path($out_root);

my @results;

for my $r (@runs) {
  my $name     = $r->{name};
  my $proj_dir = File::Spec->catdir($out_root, $name);

  # Logs OUTSIDE the project directory (prevents recreating $proj_dir)
  my $logs_dir = File::Spec->catdir($out_root, "_ci_logs", $name);
  make_path($logs_dir);

  # Clean previous run (must happen BEFORE mkcppproj)
  if (-d $proj_dir) {
    remove_tree($proj_dir, { safe => 0, keep_root => 0 });
    die "Failed to delete existing dir: $proj_dir\n" if -d $proj_dir;
  }

  my $build_dir = File::Spec->catdir($proj_dir, "build");

  my $start_iso = iso_utc();
  my $t0 = time();

  # 1) Run mkcppproj.pl
  my @mkcmd = ($^X, $mkcppproj, "--force", @{$r->{argv}});
  my $mklog = File::Spec->catfile($logs_dir, "01_mkcppproj.log");
  my $mk_exit = run_cmd_to_log(cwd => $out_root, logfile => $mklog, cmdref => \@mkcmd);

  my ($cfg_exit, $bld_exit, $tst_exit) = (999, 999, 999);

  if ($mk_exit == 0) {
    make_path($build_dir);

    # 2) Configure
    my @cfgcmd;
    if ($generator ne "") {
      @cfgcmd = ("cmake", "-G", $generator, "-S", $proj_dir, "-B", $build_dir);
    } else {
      @cfgcmd = ("cmake", "-S", $proj_dir, "-B", $build_dir);
    }
    my $cfglog = File::Spec->catfile($logs_dir, "02_configure.log");
    $cfg_exit = run_cmd_to_log(cwd => $proj_dir, logfile => $cfglog, cmdref => \@cfgcmd);

    # 3) Build
    if ($cfg_exit == 0) {
      my @bldcmd = ("cmake", "--build", $build_dir);
      if ($parallel && $parallel > 0) {
        push @bldcmd, "--parallel", $parallel;
      }
      my $bldlog = File::Spec->catfile($logs_dir, "03_build.log");
      $bld_exit = run_cmd_to_log(cwd => $proj_dir, logfile => $bldlog, cmdref => \@bldcmd);
    }

    # 4) Optional: ctest
    if ($do_ctest && $cfg_exit == 0 && $bld_exit == 0) {
      my @tstcmd = ("ctest", "--test-dir", $build_dir, "--output-on-failure");
      my $tstlog = File::Spec->catfile($logs_dir, "04_ctest.log");
      $tst_exit = run_cmd_to_log(cwd => $proj_dir, logfile => $tstlog, cmdref => \@tstcmd);
    } else {
      $tst_exit = ($do_ctest ? 999 : 0);
    }
  }

  my $elapsed = time() - $t0;
  my $end_iso = iso_utc();

  my $success = ($mk_exit == 0 && $cfg_exit == 0 && $bld_exit == 0);
  $success &&= ($do_ctest ? ($tst_exit == 0) : 1);

  push @results, {
    name      => $name,
    proj_dir  => $proj_dir,
    start_utc => $start_iso,
    end_utc   => $end_iso,
    seconds   => sprintf("%.3f", $elapsed),
    mk_exit   => $mk_exit,
    cfg_exit  => $cfg_exit,
    bld_exit  => $bld_exit,
    tst_exit  => $tst_exit,
    success   => $success ? 1 : 0,
    logs_dir  => $logs_dir,
  };
}

# Write summaries
my $csv = "name,success,mk_exit,cfg_exit,bld_exit,tst_exit,seconds,proj_dir,logs_dir,start_utc,end_utc\n";
for my $res (@results) {
  $csv .= join(",",
    $res->{name},
    $res->{success},
    $res->{mk_exit},
    $res->{cfg_exit},
    $res->{bld_exit},
    $res->{tst_exit},
    $res->{seconds},
    $res->{proj_dir},
    $res->{logs_dir},
    $res->{start_utc},
    $res->{end_utc}
  ) . "\n";
}

my $csv_path  = File::Spec->catfile($out_root, "build_summary.csv");
my $json_path = File::Spec->catfile($out_root, "build_summary.json");
write_text($csv_path,  $csv);
write_text($json_path, encode_json(\@results) . "\n");

# Print a human summary
print "\nBuild Summary\n";
print "=============\n";
for my $res (@results) {
  printf "%-18s  %s  (mk=%d cfg=%d build=%d%s)  %ss\n",
    $res->{name},
    ($res->{success} ? "SUCCESS" : "FAIL"),
    $res->{mk_exit}, $res->{cfg_exit}, $res->{bld_exit},
    ($do_ctest ? " test=$res->{tst_exit}" : ""),
    $res->{seconds};
}
print "\nWrote:\n  $csv_path\n  $json_path\n";
exit(0);
