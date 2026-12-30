import Foundation

/// S3 Role-Free Style Group Clustering:
/// Clusters units strictly by visual style (fontPt, weight, Lab color <= 6, family, highlight)
/// with NO role stratification, then computes median fontPt (with CJK scale k) & median ink per group.
public enum V3StyleGrouper {
    /// CJK glyphs fill a larger fraction of the em-square than Latin glyphs;
    /// initial value 0.94 per v3 spec Section 3 (S3).
    public static let defaultCJKFontScale: Double = 0.94

    public struct ClusterInput: Sendable {
        public var unitID: String
        public var style: V3TextStyle
        public var isFlow: Bool
        public var orientationBucket: Int
        public var isUIControl: Bool

        public init(
            unitID: String,
            style: V3TextStyle,
            isFlow: Bool = false,
            orientationBucket: Int = 0,
            isUIControl: Bool = false
        ) {
            self.unitID = unitID
            self.style = style
            self.isFlow = isFlow
            self.orientationBucket = orientationBucket
            self.isUIControl = isUIControl
        }
    }

    public static func cluster(
        inputs: [ClusterInput],
        cjkFontScale: Double = defaultCJKFontScale
    ) -> (groups: [V3StyleGroup], unitToGroupID: [String: String]) {
        guard !inputs.isEmpty else { return ([], [:]) }

        // Deterministic order
        let sorted = inputs.sorted { $0.unitID < $1.unitID }
        var buckets: [[ClusterInput]] = []

        for item in sorted {
            let itemLab = item.style.ink.toLab()
            let hasHL = item.style.highlight != nil

            if let matchIdx = buckets.firstIndex(where: { bucket in
                let rep = bucket[0].style
                let repHeavy = (rep.weight == .semibold || rep.weight == .bold)
                let itemHeavy = (item.style.weight == .semibold || item.style.weight == .bold)
                guard bucket[0].isFlow == item.isFlow,
                      bucket[0].orientationBucket == item.orientationBucket,
                      bucket[0].isUIControl == item.isUIControl,
                      repHeavy == itemHeavy,
                      rep.family == item.style.family,
                      (rep.highlight != nil) == hasHL else {
                    return false
                }
                let ptDiff = abs(rep.fontPt - item.style.fontPt)
                guard ptDiff <= 0.75 else { return false }
                return bucket.allSatisfy { $0.style.ink.toLab().deltaE(to: itemLab) <= 3.0 }
            }) {
                buckets[matchIdx].append(item)
            } else {
                buckets.append([item])
            }
        }

        // Sort buckets deterministically by (fontPt desc, unitID asc)
        buckets.sort { a, b in
            let pa = a.map(\.style.fontPt).sorted()[a.count / 2]
            let pb = b.map(\.style.fontPt).sorted()[b.count / 2]
            if abs(pa - pb) > 0.01 { return pa > pb }
            return a[0].unitID < b[0].unitID
        }

        var groups: [V3StyleGroup] = []
        var unitToGroupID: [String: String] = [:]

        for (idx, bucket) in buckets.enumerated() {
            let gid = "sg\(idx + 1)"
            let pts = bucket.map(\.style.fontPt).sorted()
            let medPt = pts[pts.count / 2]
            let snappedPt = ((medPt * cjkFontScale) * 2.0).rounded() / 2.0
            let rs = bucket.map(\.style.ink.r).sorted()
            let gs = bucket.map(\.style.ink.g).sorted()
            let bs = bucket.map(\.style.ink.b).sorted()
            let m = bucket.count / 2
            let medInk = V3RGB(r: rs[m], g: gs[m], b: bs[m])
            let rep = bucket[0].style
            let groupStyle = V3TextStyle(
                fontPt: max(8.0, snappedPt),
                weight: rep.weight,
                ink: medInk,
                family: rep.family,
                highlight: rep.highlight
            )
            let memberIDs = bucket.map(\.unitID)
            for uid in memberIDs {
                unitToGroupID[uid] = gid
            }
            groups.append(V3StyleGroup(id: gid, style: groupStyle, scale: 1.0, memberIDs: memberIDs))
        }

        return (groups, unitToGroupID)
    }
}
