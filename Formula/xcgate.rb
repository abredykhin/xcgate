class Xcgate < Formula
  desc "Kernel-locked Xcode build queue, simulator lease pool, and memory pressure gate"
  homepage "https://github.com/abredykhin/xcgate"
  head "https://github.com/abredykhin/xcgate.git", branch: "main"
  license "MIT"

  depends_on :macos
  depends_on macos: :sonoma

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release"
    bin.install ".build/release/xcgate"
  end

  test do
    assert_match "xcgate", shell_output("#{bin}/xcgate --version")
    assert_match "USAGE:", shell_output("#{bin}/xcgate --help")
  end
end
