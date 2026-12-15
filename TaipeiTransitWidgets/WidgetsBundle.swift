import WidgetKit
import SwiftUI

@main
struct TaipeiTransitWidgetsBundle: WidgetBundle {
    var body: some Widget {
        TransitWidget()
        TransitLiveActivityWidget()
    }
}
