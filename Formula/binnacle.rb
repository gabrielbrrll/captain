# Homebrew formula (skeleton). Publish a tagged release, then fill in `url` + `sha256`.
# Usage once published:  brew install gabrielbrrll/tap/binnacle
class Binnacle < Formula
  desc "Free, open-source Mac menu-bar advisor for resource health"
  homepage "https://github.com/gabrielbrrll/binnacle"
  url "https://github.com/gabrielbrrll/binnacle/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "bd89be94596ce78b2af182351035b35ba2cc0ef14699f82da576444266dfc368"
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
