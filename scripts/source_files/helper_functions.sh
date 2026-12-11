#!/usr/bin/env bash
#
# File-rewriting helpers used by the release scripts.
#
# The version-bump file list lives here and is the single source of truth:
# release.sh uses it to validate the shape of a resumed tag and to bump every
# file that carries the JGiven version.

#Update the version property in a gradle properties file
function update_version(){
  [ $# -eq 2 ] || return 11
  local target_version="$1"
  local target_file="$2"
  local version_property="version"
  local version_matcher="${version_property}=.*"
  if grep -E "${version_matcher}" "${target_file}">/dev/null ;then
    sed -i -e "s/${version_matcher}/${version_property}=${target_version}/" "${target_file}" || return 12
  else
    printf "Could not find version property to replace in file %s\n" "${target_file}"
    return 13
  fi
  return 0
}

function update_maven_version() {
  [ $# -eq 2 ] || return 11
  local target_version="$1"
  local target_file="$2"
  local version_property="jgiven.version"
  local version_matcher="<${version_property}>.*<\/${version_property}>"
  if grep -E -q "${version_matcher}" "${target_file}" ;then
    sed -i -e "s/${version_matcher}/<${version_property}>${target_version}<\/${version_property}>/" "${target_file}" || return 12
  else
    printf "Could not find version property to replace in file %s\n" "${target_file}"
    return 13
  fi
  return 0
}

#Update the version property in an sbt file, which requires the version to be quoted
function update_scala_version() {
  [ $# -eq 2 ] || return 21
  local target_version="$1"
  local target_file="$2"
  local version_property="jgivenVersion"
  local version_matcher="${version_property} = .*"
  if grep -E "${version_matcher}" "${target_file}" >/dev/null ;then
    sed -i -e "s/${version_matcher}/${version_property} = \"${target_version}\"/" "${target_file}" || return 22
  else
    printf "Could not find version property to replace in file %s\n" "${target_file}"
    return 23
  fi
  return 0
}

# Files that carry the version as a Gradle property (version=<v>).
function version_gradle_property_files() {
  printf '%s\n' \
    "gradle.properties" \
    "example-projects/junit5/gradle.properties" \
    "example-projects/spock/gradle.properties" \
    "example-projects/testng/gradle.properties" \
    "example-projects/android/gradle.properties" \
    "example-projects/kotlin/gradle.properties" \
    "example-projects/selenium/gradle.properties" \
    "example-projects/spring-boot/gradle.properties" \
    "example-projects/java26-module/gradle.properties"
}

# Files that carry the version as an sbt property (jgivenVersion = "<v>").
function version_scala_files() {
  printf '%s\n' "example-projects/scala/build.sbt"
}

# Files that carry the version as a Maven property (<jgiven.version><v></...>).
function version_maven_files() {
  printf '%s\n' \
    "example-projects/java21/pom.xml" \
    "example-projects/maven/pom.xml" \
    "jgiven-maven-plugin/src/test/resources/sampleProject/pom.xml"
}

# The complete set of files a version bump touches. release.sh uses this list
# to validate that a resumed tag is a version-bump commit.
function version_bump_files() {
  version_gradle_property_files
  version_scala_files
  version_maven_files
}

function updateAllVersionInformation() {
  [ $# -eq 1 ] || return 31
  local VERSION="$1"
  local file

  printf "Updating version in gradle.properties..."
  while IFS= read -r file; do
    update_version "${VERSION}" "${file}" || return $?
  done < <(version_gradle_property_files)
  printf "Done.\n"

  printf "Updating version in scala files..."
  while IFS= read -r file; do
    update_scala_version "${VERSION}" "${file}" || return $?
  done < <(version_scala_files)
  printf "Done.\n"

  printf "Updating version in maven files..."
  while IFS= read -r file; do
    update_maven_version "${VERSION}" "${file}"
  done < <(version_maven_files)
  printf "Done.\n"
}

function runGradleTestOnGivenProject() {
    [ $# -eq 2 ] || return 41
    local givenProject="$1"
    local VERSION="$2"

    ./gradlew -p $givenProject clean test -Pversion=$VERSION
}

function runScalaTest() {
    pushd example-projects/scala > /dev/null
    sbt test jgivenReport
    popd  > /dev/null
}

function runAndroidTestOnGivenProject() {
    [ $# -eq 2 ] || return 51
    local givenProject="$1"
    local VERSION="$2"

    ./gradlew -p $givenProject clean test connectedAndroidTest -Pversion=$VERSION
}

function runMavenTestOnGivenProject() {
    [ $# -eq 2 ] || return 61
    local givenProject="$1"
    local VERSION="$2"

    mvn -U -f $givenProject clean test -Djgiven.version=$VERSION
}
