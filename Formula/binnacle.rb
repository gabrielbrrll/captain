# Homebrew formula (skeleton). Publish a tagged release, then fill in `url` + `sha256`.
# Usage once published:  brew install gabrielbrrll/tap/binnacle
class Binnacle < Formula
  desc "Free, open-source Mac menu-bar advisor for resource health"
  homepage "https://github.com/gabrielbrrll/binnacle"
  url "https://github.com/gabrielbrrll/binnacle/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "f8fe0c19715fa30c0cbee2fdc3ccebd2009b542a93cb7b81bbc98f6ea73f409e"
  license "MIT"

  depends_on xcode: ["14.0", :build]
  depends_on :macos

  def install
    system "swift", "build", "-c", "release", "--disable-sandbox"
    bin.install ".build/release/Binnacle" => "binnacle"
  end

  def caveats
    <<~EOS
      Binnacle is a menu-bar app. Run `binnacle` to launch it, or install it as a
      login item with the repo's ./install.sh (loads the com.binnacle.menubar
      launch agent).
    EOS
  end

  test do
    assert_path_exists bin/"binnacle"
  end
end
