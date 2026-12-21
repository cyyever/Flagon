// Copyright (c) 2026 cyy. All rights reserved.

import SwiftUI

// Select SwiftUI's property wrapper explicitly: the SDK's same-name State macro
// requires a SwiftUIMacros plugin that Command Line Tools do not provide.
typealias PropertyState<Value> = SwiftUI.State<Value>
