import com.cognitrack.cognitrack_mobile.CaptureBoundary;
public class CaptureBoundarySmoke {
  static void check(boolean condition, String reason) {
    if (!condition) throw new AssertionError(reason);
  }
  public static void main(String[] args) {
    CaptureBoundary boundary = CaptureBoundary.INSTANCE;
    check(boundary.current() == null, "initial grant must be absent");
    String ownerA = "a".repeat(64), ownerB = "b".repeat(64);
    String tokenA = "11111111-1111-4111-8111-111111111111";
    String tokenB = "22222222-2222-4222-8222-222222222222";
    var a = boundary.begin(ownerA, tokenA, 1);
    check(a.getSinceMs() > 1, "history before native grant must not be captured");
    check(boundary.current(tokenA) == a, "A must own A grant");
    check(boundary.current(tokenB) == null, "B must not read A grant");
    check(boundary.begin(ownerA, tokenA, 1) == a, "duplicate start must be idempotent");
    var b = boundary.begin(ownerB, tokenB, 1);
    check(!boundary.isCurrent(a), "A must be invalid after B begins");
    check(!boundary.end(tokenA), "late A stop must not end B");
    check(boundary.current(tokenB) == b, "B grant must remain current");
    check(boundary.end(tokenB), "B stop must end B");
    check(boundary.current() == null, "no grant remains after stop");
    try { boundary.begin("invalid", tokenA, 1); throw new AssertionError("invalid owner accepted"); }
    catch (IllegalArgumentException expected) { }
    System.out.println("PASS: native CaptureBoundary (compiled liveDebug) — initial state, timestamp fence, owner/token binding, duplicate begin, late end, revocation, invalid owner");
  }
}
