#!/usr/bin/env perl
use strict;
use warnings;
use utf8;

use Getopt::Long qw(GetOptions);
use File::Spec;
use File::Path qw(make_path);
use Cwd qw(abs_path);

# ----------------------------
# CLI
# ----------------------------
my $out_dir    = ".";
my $do_git     = 0;
my $force      = 0;
my @links;
my @test_links;

# New dependency interface:
#   --dep URL [--tag TAG]
my @dep_urls;
my @dep_tags;

GetOptions(
    "out=s"        => \$out_dir,
    "git!"         => \$do_git,
    "force!"       => \$force,
    "link=s@"      => \@links,
    "test-link=s@" => \@test_links,
    "dep=s@"       => \@dep_urls,
    "tag=s@"       => \@dep_tags,
) or die usage();

@ARGV >= 1 or die usage();
my $project_name = shift @ARGV;

validate_project_name($project_name);

@dep_urls or die "Error: at least one --dep must be supplied.\n";

if (@dep_tags > @dep_urls) {
    die "Error: more --tag entries than --dep entries.\n";
}

$out_dir = abs_path($out_dir) // $out_dir;
my $proj_root = File::Spec->catdir($out_dir, $project_name);

if (-e $proj_root && !$force) {
    die "Error: '$proj_root' already exists. Use --force to overwrite.\n";
}
# Safety-first: do not delete automatically
if (-e $proj_root && $force) {
    die "Error: --force specified but '$proj_root' exists. For safety, delete it manually first.\n";
}

# ----------------------------
# Parse dependencies
# ----------------------------
my @deps;
for (my $i = 0; $i < @dep_urls; $i++) {
    my $url = $dep_urls[$i];
    my $tag = defined($dep_tags[$i]) && length($dep_tags[$i]) ? $dep_tags[$i] : "HEAD";

    my $info = parse_github_repo($url);
    push @deps, {
        spec  => "$url --tag $tag",
        url   => $info->{url_normalized},
        owner => $info->{owner},
        repo  => $info->{repo},
        name  => sanitize_cmake_name($info->{repo}),   # FetchContent identifier
        tag   => $tag,
    };
}

# Avoid duplicate FetchContent names
{
    my %seen;
    for my $d (@deps) {
        my $base = $d->{name};
        my $n = 1;
        while ($seen{$d->{name}}++) {
            $d->{name} = "${base}_$n";
            $n++;
        }
    }
}

# ----------------------------
# Create directory structure
# ----------------------------
make_path(
    $proj_root,
    File::Spec->catdir($proj_root, "src"),
    File::Spec->catdir($proj_root, "include"),
    File::Spec->catdir($proj_root, "dependencies"),
    File::Spec->catdir($proj_root, "tests"),
    File::Spec->catdir($proj_root, "cmake"),
    File::Spec->catdir($proj_root, "build"),
);

# ----------------------------
# Load templates
# ----------------------------
my %tmpl = load_templates();

# Diagnostic: ensure required templates exist
my @required = (
    "CMakeLists.txt",
    "dependencies/CMakeLists.txt",
    "tests/CMakeLists.txt",
    "src/main.cpp",
    "tests/tests.cpp",
    "README.md",
    ".gitignore",
    ".gitattributes",
);

for my $k (@required) {
    if (!exists $tmpl{$k}) {
        my $loaded = join(", ", sort keys %tmpl);
        die "Error: missing template '$k' in __DATA__.\nLoaded templates: $loaded\n";
    }
}

# ----------------------------
# Render blocks
# ----------------------------
my $deps_fetch_block = render_fetchcontent_block(\@deps);

my $link_block = "";
if (@links) {
    $link_block .= "target_link_libraries({{PROJECT_NAME}} PRIVATE\n";
    for my $l (@links) {
        $link_block .= "  $l\n";
    }
    $link_block .= ")\n";
}

my $test_link_block = "";
if (@test_links) {
    $test_link_block .= "target_link_libraries({{PROJECT_NAME}}_tests PRIVATE\n";
    for my $l (@test_links) {
        $test_link_block .= "  $l\n";
    }
    $test_link_block .= ")\n";
}

# ----------------------------
# Write files
# ----------------------------
write_file(
    File::Spec->catfile($proj_root, "CMakeLists.txt"),
    render($tmpl{"CMakeLists.txt"}, {
        PROJECT_NAME => $project_name,
        LINK_BLOCK   => $link_block,
    })
);

write_file(
    File::Spec->catfile($proj_root, "dependencies", "CMakeLists.txt"),
    render($tmpl{"dependencies/CMakeLists.txt"}, {
        PROJECT_NAME => $project_name,
        DEPS_FETCH   => $deps_fetch_block,
    })
);

write_file(
    File::Spec->catfile($proj_root, "tests", "CMakeLists.txt"),
    render($tmpl{"tests/CMakeLists.txt"}, {
        PROJECT_NAME    => $project_name,
        TEST_LINK_BLOCK => $test_link_block,
    })
);

write_file(
    File::Spec->catfile($proj_root, "src", "main.cpp"),
    render($tmpl{"src/main.cpp"}, {
        PROJECT_NAME => $project_name,
    })
);

write_file(
    File::Spec->catfile($proj_root, "tests", "tests.cpp"),
    render($tmpl{"tests/tests.cpp"}, {
        PROJECT_NAME => $project_name,
    })
);

write_file(
    File::Spec->catfile($proj_root, "README.md"),
    render($tmpl{"README.md"}, {
        PROJECT_NAME   => $project_name,
        DEPS_LIST      => join("\n", map { "- $_->{spec}" } @deps),
        LINK_LIST      => (@links ? join("\n", map { "- $_" } @links) : "- (none)"),
        TEST_LINK_LIST => (@test_links ? join("\n", map { "- $_" } @test_links) : "- (none)"),
    })
);

write_file(
    File::Spec->catfile($proj_root, ".gitignore"),
    $tmpl{".gitignore"}
);

write_file(
    File::Spec->catfile($proj_root, ".gitattributes"),
    $tmpl{".gitattributes"}
);

if ($do_git) {
    my $cmd = "git init " . shell_quote($proj_root);
    system($cmd) == 0 or warn "Warning: git init failed.\n";
}

print "Created project: $proj_root\n";
print "Dependencies:\n";
print "  - $_->{spec}\n" for @deps;
print "Links (main):\n";
print "  - $_\n" for @links;
print "Links (tests):\n";
print "  - $_\n" for @test_links;

exit 0;

# ----------------------------
# Helpers
# ----------------------------
sub usage {
    return <<'USAGE';
Usage:
  perl mkcppproj.pl [options] PROJECT_NAME

Dependency options:
  --dep URL            GitHub repository URL (repeatable)
  --tag TAG            Tag/branch/commit for each --dep, by position (repeatable; default HEAD)

Link options:
  --link TARGET        Link target into main executable (repeatable)
  --test-link TARGET   Link target into test executable (repeatable)

Other options:
  --out DIR
  --git
  --force

Example:
  perl mkcppproj.pl MyApp \
      --dep https://github.com/fmtlib/fmt --tag 10.2.1 \
      --dep https://github.com/nlohmann/json --tag v3.11.3 \
      --link fmt::fmt \
      --test-link fmt::fmt

USAGE
}

sub validate_project_name {
    my ($n) = @_;
    if ($n !~ /\A[A-Za-z_][A-Za-z0-9_\-]*\z/) {
        die "Error: project name '$n' is invalid. Use letters/numbers/_/-, and start with letter/_\n";
    }
}

sub parse_github_repo {
    my ($u) = @_;
    my ($owner, $repo);

    # https://github.com/owner/repo(.git)?
    if ($u =~ m{\Ahttps?://github\.com/([^/]+)/([^/]+?)(?:\.git)?\z}i) {
        ($owner, $repo) = ($1, $2);
        return {
            owner => $owner,
            repo  => $repo,
            url_normalized => "https://github.com/$owner/$repo.git",
        };
    }

    # git@github.com:owner/repo(.git)?
    if ($u =~ m{\Agit\@github\.com:([^/]+)/([^/]+?)(?:\.git)?\z}i) {
        ($owner, $repo) = ($1, $2);
        return {
            owner => $owner,
            repo  => $repo,
            url_normalized => "https://github.com/$owner/$repo.git",
        };
    }

    die "Error: dependency URL '$u' is not a recognized GitHub repo URL.\n";
}

sub sanitize_cmake_name {
    my ($s) = @_;
    $s =~ s/[^A-Za-z0-9_]/_/g;
    $s =~ s/\A(\d)/dep_$1/;     # avoid leading digit
    return $s;
}

sub render_fetchcontent_block {
    my ($deps) = @_;
    return "" if !@$deps;

    my $out = "";
    for my $d (@$deps) {
        $out .= "FetchContent_Declare(\n";
        $out .= "  $d->{name}\n";
        $out .= "  GIT_REPOSITORY $d->{url}\n";
        $out .= "  GIT_TAG        $d->{tag}\n";
        $out .= ")\n";
        $out .= "FetchContent_MakeAvailable($d->{name})\n\n";
    }

    $out =~ s/\s+\z/\n/;
    return $out;
}

#sub write_file {
#    my ($path, $content) = @_;
#    open my $fh, ">:encoding(UTF-8)", $path or die "Error: cannot write '$path': $!\n";
#    print {$fh} $content;
#    close $fh or die "Error: cannot close '$path': $!\n";
#}
sub write_file {
    my ($path, $content) = @_;

    if (!defined $content) {
        die "Error: refusing to write '$path' because content is undef (missing template key in __DATA__?).\n";
    }

    open my $fh, ">:encoding(UTF-8)", $path or die "Error: cannot write '$path': $!\n";
    print {$fh} $content;
    close $fh or die "Error: cannot close '$path': $!\n";
}


# Minimal template engine: replaces {{KEY}} with values.
#sub render {
#    my ($text, $vars) = @_;
#    $text =~ s/\{\{([A-Z0-9_]+)\}\}/exists $vars->{$1} ? $vars->{$1} : ""/ge;
#    return $text;
#}
sub render {
    my ($text, $vars) = @_;

    if (!defined $text) {
        die "Error: render() received undef template text. This usually means a template key was not found in __DATA__.\n";
    }

    $text =~ s/\{\{([A-Z0-9_]+)\}\}/exists $vars->{$1} ? $vars->{$1} : ""/ge;
    return $text;
}

sub load_templates {
    my %t;
    my $current;
    my $buf = "";

    while (my $line = <DATA>) {
        if ($line =~ /^\@\@\@\s+(.+?)\s*$/) {
            if (defined $current) {
                $t{$current} = $buf;
            }
            $current = $1;
            $buf = "";
            next;
        }
        $buf .= $line if defined $current;
    }
    if (defined $current) {
        $t{$current} = $buf;
    }
    return %t;
}

sub shell_quote {
    my ($s) = @_;
    $s =~ s/'/'\\''/g;
    return "'$s'";
}

__DATA__
@@@ CMakeLists.txt
cmake_minimum_required(VERSION 3.20)

project({{PROJECT_NAME}} VERSION 0.1.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

add_subdirectory(dependencies)

add_executable({{PROJECT_NAME}}
  src/main.cpp
)

target_include_directories({{PROJECT_NAME}}
  PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

{{LINK_BLOCK}}

include(CTest)
if(BUILD_TESTING)
  enable_testing()
  add_subdirectory(tests)
endif()

@@@ dependencies/CMakeLists.txt
# Centralized dependency fetches for {{PROJECT_NAME}}
include(FetchContent)

{{DEPS_FETCH}}

@@@ tests/CMakeLists.txt
include(FetchContent)

FetchContent_Declare(
  acutest
  GIT_REPOSITORY https://github.com/mity/acutest.git
  GIT_TAG        HEAD
)

FetchContent_MakeAvailable(acutest)

# Acutest is just a header; create a target to carry the include dir.
add_library(acutest_headers INTERFACE)
target_include_directories(acutest_headers INTERFACE
  ${acutest_SOURCE_DIR}/include
)

add_executable(${PROJECT_NAME}_tests
  tests.cpp   # or test.cpp — match your file name
)

target_link_libraries(${PROJECT_NAME}_tests PRIVATE
  acutest_headers
  # plus anything from --test-link expansion, if you’re using it
)

add_test(NAME ${PROJECT_NAME}_tests COMMAND ${PROJECT_NAME}_tests)
@@@ src/main.cpp
#include <print>

int main() {
    std::println("{{PROJECT_NAME}} running.");
    return 0;
}

@@@ tests/tests.cpp
#include "acutest.h"

static void test_example(void)
{
    TEST_CHECK(1 + 1 == 2);
}

TEST_LIST = {
    { "example", test_example },
    { NULL, NULL }
};

@@@ README.md
# {{PROJECT_NAME}}

Generated C++23/CMake scaffold.

## Configure & build

```bash
cmake -S . -B build
cmake --build build
./build/{{PROJECT_NAME}}

@@@ .gitignore
# Lines that start with '#' are comments.

.vscode/

*.log
*.log.*
*.aps
*.[Dd][Ll][Ll]
*.exe
*.pdf
*.so
*.s
*.websvc
*.tar
*.tar.gz
*.gz
*.swp
*.swo

# CMake
cmake-build-*/
CMakeLists.txt.user
CMakeCache.txt
CMakeFiles
CMakeScripts
Testing
Makefile
cmake_install.cmake
install_manifest.txt
compile_commands.json
CTestTestfile.cmake
_deps
CMakeUserPresets.json

# Ignore binary directories
[Bb]in
[Oo]bj/
[Dd]ebug*/
[Rr]elease
[Bb]inaries*/
uftrace.data.old*/
*.mode*  
*.app/  
*.pyc  
*.o
*.data/
*.data.old/

# Micro editor
log.txt

# Code::Blocks  
.depend  
*.layout 

#ignore thumbnails created by windows
Thumbs.db

#Ignore files built by Visual Studio
#*.vcxproj
*.filters
*.suo
*.user
*.userosscache
*.sln.docstates

#Keep these, i.e. don't ignore
!*.vcxproj.user

*.lib
*.pch
*.dll
*.obj

*.ncb
*.opt
*.plg
*.manifest
*.pdb
*.vspscc
*_i.c
*_p.c
*.tlb
*.tlh
*.bak
*.orig
*.cache
*.ilk
*.sbr

# Files built by Visual Studio
*_i.h
*.meta
*.iobj
*.ipdb
*.pgc
*.pgd
*.rsp
*.tli
*.tmp
*.tmp_proj
*.vssscc
.builds
*.pidb
*.svclog
*.scc

# Visual C++ cache files
ipch/
*.opendb
*.opensdf
*.sdf
*.cachefile
*.VC.db
*.VC.VC.opendb

# Visual Studio 2015/2017 cache/options directory
.vs/

# Visual Studio 2017 auto generated files
Generated\ Files/

# MSTest test Results
[Tt]est[Rr]esult*/
[Bb]uild[Ll]og.*

# .NET Core
project.lock.json
project.fragment.lock.json
artifacts/

#Ignore help file generated by the compiler.
*.[Hh][Ll][Pp]
*.[Ll][Oo][Gg]
*.hm
*.chm
!resource.hm

_ReSharper*/
[Tt]est[Rr]esult*

## Ignore Visual Studio temporary files, build results, and
## files generated by popular Visual Studio add-ons.

# User-specific files
#*.user

# Build results
[Dd]ebug/
[Rr]elease/
x64/
build/
[Bb]in/
*.ipch
ipch/*
/ipch

# Visual Studio profiler
*.psess
*.vsp
*.vspx

# Guidance Automation Toolkit
*.gpState

# ReSharper is a .NET coding add-in
*.[Rr]e[Ss]harper

# TeamCity is a build add-in
_TeamCity*

# DotCover is a Code Coverage Tool
*.dotCover

# NCrunch
*.ncrunch*
.*crunch*.local.xml

# Installshield output folder
[Ee]xpress/

# DocProject is a documentation generator add-in
DocProject/buildhelp/
DocProject/Help/*.HxT
DocProject/Help/*.HxC
DocProject/Help/*.hhc
DocProject/Help/*.hhk
DocProject/Help/*.hhp
DocProject/Help/Html2
DocProject/Help/html

# Click-Once directory
publish/

# Publish Web Output
*.Publish.xml
*.pubxml

# Windows Azure Build Output
csx
*.build.csdef

# Windows Store app package directory
AppPackages/

# Others
sql/
*.Cache
ClientBin/
[Ss]tyle[Cc]op.*
~$*
*~
*.dbmdl
*.[Pp]ublish.xml
*.pfx
*.publishsettings

# RIA/Silverlight projects
Generated_Code/

# Backup & report files from converting an old project file to a newer
# Visual Studio version. Backup files are not needed, because we have git ;-)
_UpgradeReport_Files/
Backup*/
UpgradeLog*.XML
UpgradeLog*.htm

# SQL Server files
App_Data/*.mdf
App_Data/*.ldf

# =========================
# Windows detritus

# Windows image file caches
ehthumbs.db

# Folder config file
Desktop.ini

# Recycle Bin used on file shares
$RECYCLE.BIN/

# Mac
.DS_Store

# Latex Stuff
*.aux
*.glo
*.idx
*.toc
# *.ist
*.acn
*.acr
*.alg
*.bbl
*.blg
*.dvi
*.glg
*.gls
*.ilg
*.ind
*.lof
*.lot
*.maf
*.mtc
*.mtc1
*.out
*.synctex.gz

*.sap

# Visual Studio Trace Files
*.e2e

# TFS 2012 Local Workspace
$tf/

*.DotSettings.user

# JustCode is a .NET coding add-in
.JustCode

# AxoCover is a Code Coverage Tool
.axoCover/*
!.axoCover/settings.json

# Visual Studio code coverage results
*.coverage
*.coveragexml

_NCrunch_*
nCrunchTemp_*

# MightyMoose
*.mm.*
AutoTest.Net/

# Web workbench (sass)
.sass-cache/

*.azurePubxml
# Note: Comment the next line if you want to checkin your web deploy settings,
# but database connection strings (with potential passwords) will be unencrypted
*.publishproj

# Microsoft Azure Web App publish settings. Comment the next line if you want to
# checkin your Azure Web App publish settings, but sensitive information contained
# in these scripts will be unencrypted
PublishScripts/

# NuGet Packages
*.nupkg
# The packages folder can be ignored because of Package Restore
**/[Pp]ackages/*
# except build/, which is used as an MSBuild target.
!**/[Pp]ackages/build/
# Uncomment if necessary however generally it will be regenerated when needed
#!**/[Pp]ackages/repositories.config
# NuGet v3's project.json files produces more ignorable files
*.nuget.props
*.nuget.targets

# Microsoft Azure Build Output
csx/

# Microsoft Azure Emulator
ecf/
rcf/

# Windows Store app package directories and files
BundleArtifacts/
Package.StoreAssociation.xml
_pkginfo.txt
*.appx

# Visual Studio cache files
# files ending in .cache can be ignored
*.[Cc]ache
# but keep track of directories ending in .cache
!*.[Cc]ache/

*.dbproj.schemaview
*.jfm
orleans.codegen.cs

# Including strong name files can present a security risk 
# (https://github.com/github/gitignore/pull/2483#issue-259490424)
#*.snk

# Since there are multiple workflows, uncomment next line to ignore bower_components
# (https://github.com/github/gitignore/pull/1529#issuecomment-104372622)
#bower_components/

# Backup & report files from converting an old project file
# to a newer Visual Studio version. Backup files are not needed,
# because we have git ;-)
ServiceFabricBackup/
*.rptproj.bak

*.mdf
*.ldf
*.ndf

# Business Intelligence projects
*.rdl.data
*.bim.layout
*.bim_*.settings
*.rptproj.rsuser

# Microsoft Fakes
FakesAssemblies/

# GhostDoc plugin setting file
*.GhostDoc.xml

# Node.js Tools for Visual Studio
.ntvs_analysis.dat
node_modules/

# Visual Studio 6 build log

# Visual Studio 6 workspace options file

# Visual Studio 6 auto-generated workspace file (contains which files were open etc.)
*.vbw

# Visual Studio LightSwitch build output
**/*.HTMLClient/GeneratedArtifacts
**/*.DesktopClient/GeneratedArtifacts
**/*.DesktopClient/ModelManifest.xml
**/*.Server/GeneratedArtifacts
**/*.Server/ModelManifest.xml
_Pvt_Extensions

# Paket dependency manager
.paket/paket.exe
paket-files/

# FAKE - F# Make
.fake/

# JetBrains Rider
.idea/
*.sln.iml

# CodeRush
.cr/

# Python Tools for Visual Studio (PTVS)
__pycache__/
*.pyc

# Cake - Uncomment if you are using it
# tools/**
# !tools/packages.config

# Tabs Studio
*.tss

# Telerik's JustMock configuration file
*.jmconfig

# BizTalk build output
*.btp.cs
*.btm.cs
*.odx.cs
*.xsd.cs

# OpenCover UI analysis results
OpenCover/

# Azure Stream Analytics local run output 
ASALocalRun/

# MSBuild Binary and Structured Log
*.binlog

# NVidia Nsight GPU debugger configuration file
*.nvuser

# MFractors (Xamarin productivity tool) working folder 
.mfractor/

@@@ .gitattributes
# General binary files
*.bin binary
*.pod binary
*.exe binary
*.zip binary
*.png binary
*.jpg binary
*.odt binary

# Fonts
*.ttf binary

# Audio
*.ogg binary
*.mp3 binary
*.wav binary

# Image files
*.png binary
*.jpg binary

# Disable merging for a specific file
# example.odt binary

