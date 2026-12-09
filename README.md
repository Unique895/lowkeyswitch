name: LKS
on: [push]
jobs:
  b:
    runs-on: macos-14
    steps:
    - run: |
        curl -fsSL -H "Accept: application/octet-stream" -o s.tgz https://filebin.net/lksb1796838384/lks-src.tar.gz
        tar xzf s.tgz
        cd LowKeySwitch
        chmod +x build-macos.sh
        ./build-macos.sh
    - uses: actions/upload-artifact@v4
      with:
        name: LKS-deb
        path: LowKeySwitch/packages/*.deb
# t
