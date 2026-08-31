#!/bin/bash
# Packaging / install-layout regression test for pybind11_catkin.
# Runs inside a ros:noetic-ros-base container with the package source mounted at /src/pybind11_catkin.
#
#  1. bloom-generate rosdebian + fakeroot debian/rules binary   (dh_auto_install uses DESTDIR)
#  2. install the resulting .deb and check the installed layout
#  3. build a downstream workspace against the installed package and import the built modules
#  4. build with DESTDIR exported for the *whole* build (issue #16 / PR #19 scenario)
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
SRC=/src/pybind11_catkin
DOWNSTREAM_REPO=https://github.com/arturmiller/pybind11_examples.git

step() { echo; echo "::group::$*"; }
endstep() { echo "::endgroup::"; }
fail() { echo "::error::$*"; exit 1; }

step "apt setup"
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  python3-bloom fakeroot debhelper dpkg-dev git build-essential python3-dev python3-numpy libeigen3-dev >/dev/null
rosdep update --rosdistro noetic --include-eol-distros >/dev/null 2>&1 || rosdep update --include-eol-distros >/dev/null
endstep

step "build with DESTDIR exported globally (issue #16 / PR #19 scenario)"
# Runs before the .deb is installed so that /opt/ros/noetic cannot provide pybind11 to this build.
mkdir -p /work/dd_ws/src && cp -r "$SRC" /work/dd_ws/src/pybind11_catkin && cd /work/dd_ws
export DESTDIR=/work/destdir
catkin_make_isolated --install --cmake-args -DCMAKE_INSTALL_PREFIX=/work/dd_ws/install > /work/dd.log 2>&1 \
  || { grep -E -B2 -A6 "Error" /work/dd.log | head -40; fail "build with exported DESTDIR failed (regression of #16 / #19)"; }
unset DESTDIR
[ -f /work/destdir/work/dd_ws/install/include/pybind11_catkin/pybind11/pybind11.h ] \
  || fail "headers not installed under DESTDIR"
[ -f /work/destdir/work/dd_ws/install/share/pybind11_catkin/cmake/pybind11Config.cmake ] \
  || fail "pybind11Config.cmake not installed under DESTDIR"
[ ! -e /work/destdir/work/dd_ws/build_isolated ] \
  || fail "ExternalProject leaked its private install prefix into DESTDIR"
endstep

step "bloom-generate rosdebian"
rm -rf /work && mkdir -p /work && cp -r "$SRC" /work/pkg && cd /work/pkg
bloom-generate rosdebian --os-name ubuntu --os-version focal --ros-distro noetic
endstep

step "build .deb (fakeroot debian/rules binary)"
DEB_BUILD_OPTIONS=nocheck fakeroot debian/rules binary > /work/deb-build.log 2>&1 || { tail -60 /work/deb-build.log; fail "debian build failed"; }
ls -la /work/*.deb
endstep

step "install .deb and check layout"
dpkg -i /work/ros-noetic-pybind11-catkin_*.deb
dpkg -L ros-noetic-pybind11-catkin | grep -v "/pybind11/.*\.h$" | sort
for f in include/pybind11_catkin/pybind11/pybind11.h \
         share/pybind11_catkin/cmake/pybind11Config.cmake \
         share/pybind11_catkin/cmake/pybind11_catkin.cmake \
         share/pybind11_catkin/cmake/pybind11_catkinConfig.cmake; do
  [ -f "/opt/ros/noetic/$f" ] || fail "missing /opt/ros/noetic/$f in installed package"
done
endstep

step "check the vendored pybind11 version"
grep -H "define PYBIND11_VERSION_\(MAJOR\|MINOR\|PATCH\)" /opt/ros/noetic/include/pybind11_catkin/pybind11/detail/common.h
grep -q "define PYBIND11_VERSION_MAJOR 2" /opt/ros/noetic/include/pybind11_catkin/pybind11/detail/common.h \
  && grep -q "define PYBIND11_VERSION_MINOR 10" /opt/ros/noetic/include/pybind11_catkin/pybind11/detail/common.h \
  || fail "unexpected vendored pybind11 version"
endstep

step "downstream build (catkin_make) against the installed package"
# Focal's pybind11-dev (2.4.3) is older than PYBIND11_MINIMUM_REQUIRED_VERSION and must be ignored.
apt-get install -y -qq --no-install-recommends pybind11-dev >/dev/null
mkdir -p /work/ds_ws/src && git -C /work/ds_ws/src clone -q --depth 1 "$DOWNSTREAM_REPO"
cd /work/ds_ws
set +u; source /opt/ros/noetic/setup.bash; set -u
catkin_make -DCMAKE_BUILD_TYPE=Release VERBOSE=1 > /work/ds-build.log 2>&1 || { tail -60 /work/ds-build.log; fail "downstream build failed"; }
grep -E "CMake (Warning|Error)|Found pybind11" /work/ds-build.log || true
grep -E -- "-(I|isystem) ?/opt/ros/noetic/include/pybind11_catkin( |$)" /work/ds-build.log | grep -q "dog.cpp" \
  || fail "downstream did not compile against /opt/ros/noetic/include/pybind11_catkin (system pybind11 2.4.3 picked up?)"
catkin_make install > /work/ds-install.log 2>&1 || { tail -40 /work/ds-install.log; fail "downstream install failed"; }
endstep

cat > /work/check_imports.py <<'PY'
import cat, dog, logger, pet
d = dog.Dog("Bello")
assert d.name == "Bello", d.name
d.chase(cat.Cat())
logger.cpp_print("hello from pybind11_catkin CI")
class Kitty(pet.Pet):
    def decorateName(self, name):
        return "Kitty " + name
assert Kitty("Tom").getName() == "Kitty Tom"
print("imports OK:", dog.__file__, logger.__file__, pet.__file__)
PY

step "import the downstream modules from the devel space"
set +u; source /work/ds_ws/devel/setup.bash; set -u
python3 /work/check_imports.py
endstep

step "import the downstream modules from the install space"
# pybind11_examples installs its modules next to its scripts (lib/<pkg>), which is not on PYTHONPATH,
# and one of those scripts is called dog.py; collect the installed extension modules in a clean dir.
mkdir -p /work/installed_modules && ln -sf /work/ds_ws/install/lib/*/*.so /work/installed_modules/
ls -la /work/installed_modules
set +u; source /work/ds_ws/install/setup.bash; set -u
PYTHONPATH=/work/installed_modules python3 /work/check_imports.py
endstep

echo "ALL PACKAGING CHECKS PASSED"
