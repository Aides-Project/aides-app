import Foundation

/// Versioned application guidance, independent of installed or selected component skills.
/// The question selects fixed instructions only. Nothing here reads data or grants access.
enum BuiltinVisualizationSkill {
    static let version = 1

    static func guidance(for question: String, chinese: Bool) -> String? {
        guard let family = Family.select(question) else { return nil }
        return ["Aides chart v\(version)", chinese ? chineseRules : englishRules, family.rules(chinese: chinese)]
            .joined(separator: "\n")
    }

    /// Apply to the visible request only. A request for directions or
    /// optimization is not a request to connect the source rows as a route.
    static func geography(in intent: String) -> String? {
        guard Family.select(intent) == .geography,
              intent.range(of: #"导航|规划|最短|最快|优化|不(?:需要|用|必)|无需|禁止|\b(?:directions|navigate|plan|fastest|shortest|optimi[sz]e|without|no|not)\b"#,
                           options: .regularExpression) == nil else { return nil }
        if intent.range(of: #"路线|路径|轨迹|\broutes?\b"#, options: .regularExpression) != nil { return "route" }
        if intent.range(of: #"地图|(?:绘制|画|标出).{0,24}经纬度|\b(?:map|plot .{0,32}coordinates)\b"#,
                        options: .regularExpression) != nil { return "map" }
        return nil
    }

    /// Select one explicitly requested analysis of the current table. Never
    /// let a model swap an event for a duration, or invent a second axis.
    static func observations(in intent: String) -> String? {
        guard let family = Family.select(intent), family == .distribution || family == .schedule,
              intent.range(of: #"不(?:需要|用|必)|无需|禁止|别画|不要|\b(?:without|no|not|never)\b"#,
                           options: [.caseInsensitive, .regularExpression]) == nil else { return nil }
        let matches = Family.observations.filter {
            $0.1.firstMatch(in: intent, range: NSRange(intent.startIndex..., in: intent)) != nil
        }
        if matches.count == 1 { return matches.first?.0 }
        guard matches.isEmpty else { return nil }
        let hints = Family.hints.filter {
            $0.1.firstMatch(in: intent, range: NSRange(intent.startIndex..., in: intent)) != nil
        }
        return hints.count == 1 ? hints.first?.0 : nil
    }

    private static let englishRules = """
    Prefer one sentence for one fact, a small table for exact values. Propose a native chart only if helpful or requested. No scripts, actions or permission grants.
    Verify scope, units and data. Use only this turn's authorized source token on the block for real records. Never invent missing data or reuse prior access. Ask for missing inputs or explain errors in text.
    Provide a readable fallback with the finding, range and any filters or estimates. Label series for the legend, use text alongside color. Explain how to inspect values. On edits preserve unchanged data and recheck access.
    Chart payload requires kind and title. Optional unit, xLabel, yLabel, timeZone. With a source omit points and sample. Use exact column names for xLabel and yLabel. Sources support line, area, bar variants, pie, donut. Selected CSV also supports distribution, schedule and offline maps. Without a source always set sample=true, including functions. Use points with optional series. Omit missing values, never insert zeros or null.
    """

    private static let chineseRules = """
    单一事实用一句话，精确数值用小表。仅在有帮助或明确要求时提议原生图表。不写脚本、不执行操作、不授予权限。
    核对范围、单位和数据。真实记录只用本轮获准的块级 source 标记。不得编造或沿用旧授权，缺数据先问，失败用文字解释。
    fallback 要有可读结论、范围及筛选或估算说明。用系列名作图例，颜色配文字。说明如何查值。后续修改保留未改数据并重新核验授权。
    chart 的 payload 必填 kind、title，可加 unit、xLabel、yLabel、timeZone。有 source 时省略 points 和 sample，xLabel、yLabel 用原列名。来源支持 line、area、各类柱形图、pie、donut。所选 CSV 还支持分布、排期及离线地图。无来源时必标 sample=true，含函数和自带数值。用 points，每点可带 series。缺失值省略，不补零或 null。
    """

    private enum Family {
        case trend, comparison, composition, distribution, schedule, geography, function, unspecified

        // Match the presentation selector’s request budget, including pasted data.
        static func select(_ query: String) -> Family? {
            guard query.utf8.count <= 16_384 else { return nil }
            let range = NSRange(query.startIndex..., in: query)
            func matches(_ pattern: NSRegularExpression) -> Bool {
                pattern.firstMatch(in: query, range: range) != nil
            }
            if matches(excluded) { return nil }
            for (family, pattern) in specific where matches(pattern) { return family }
            guard matches(request) else { return nil }
            for (family, pattern) in topics where matches(pattern) { return family }
            return matches(generic) ? .unspecified : nil
        }

        // All patterns are literals in this binary, never constructed from model or user input.
        private static func pattern(_ value: String) -> NSRegularExpression {
            try! NSRegularExpression(pattern: value, options: .caseInsensitive)
        }

        private static let excluded = pattern(
            #"源码|源代码|写.{0,8}代码|纯文本|只.{0,5}(文字|表格|数值|数字)|(?:不要|不需要|无需|别).{0,5}(?:画|图|可视化)|模拟器|调参数|交互作品|画布|什么是|是什么图|图是什么|怎么画|如何绘制|图论|情节|剧情|函数定义|用法|解释一下|"# +
            #"\b(?:code|canvas|simulat(?:e|ion|or)|webgl|javascript|text only|table only|just the numbers|graph theory|plot (?:of (?:the |this |a )?(?:film|book|movie|story|novel)|twist|summary)|(?:explain|what is|how does)|(?:swift|python|array) map|map function|how (?:do i|to) (?:draw|plot|make)|(?:no|without|don't|do not) (?:a |any )?(?:plot|draw|graphs?|charts?|visualization))\b"#
        )
        static let observations = [
            ("histogram", pattern(#"直方图|\bhistograms?\b"#)),
            ("boxPlot", pattern(#"箱线|箱形图|\bbox ?plots?\b"#)),
            ("scatter", pattern(#"散点|\bscatter ?(?:plot|chart|graph)s?\b"#)),
            ("timeline", pattern(#"时间线|时间轴|\btimelines?\b"#)),
            ("gantt", pattern(#"甘特|\bgantt\b"#)),
            ("calendarHeatmap", pattern(#"日历热力|\bcalendar heat ?maps?\b"#))
        ]
        static let hints = [
            ("histogram", pattern(#"分布|\bdistribution\b"#)),
            ("boxPlot", pattern(#"异常点|离群值|\boutliers?\b"#)),
            ("scatter", pattern(#"相关性|\bcorrelation\b"#)),
            ("gantt", pattern(#"项目排期|\bproject schedule\b"#)),
            ("calendarHeatmap", pattern(#"打卡记录|\bhabit tracker\b"#))
        ]
        private static let specific: [(Family, NSRegularExpression)] = [
            (.function, pattern(#"参数曲线|函数图|函数曲线|\bparametric (?:plot|curve)\b"#)),
            (.schedule, pattern(#"甘特|日历热力|时间线图|\b(?:gantt|calendar heat ?map|timeline chart)\b"#)),
            (.geography, pattern(#"在地图|路线图上|\b(?:on a map|on the map|map these)\b"#)),
            (.distribution, pattern(#"直方图|箱线|箱形图|散点|\b(?:histograms?|scatter ?(?:plot|chart|graph)s?|box ?plots?)\b"#)),
            (.composition, pattern(#"饼图|饼状图|环形图|\b(?:pie|doughnut|donut) chart\b"#)),
            (.comparison, pattern(#"柱状|柱形|条形图|堆叠图|\b(?:bar|column) (?:chart|graph|plot)\b"#)),
            (.trend, pattern(#"折线|面积图|趋势图|\b(?:line|area|trend) (?:chart|graph|plot)\b"#))
        ]
        private static let generic = pattern(
            #"可视化|图表|作图|绘图|(?:给我|做成|画个|画一张|换成)图(?!片|像|标|案|纸|解|书)|\b(?:charts?|visuali[sz](?:e|ation)|plot|graph)\b"#
        )
        private static let request = pattern(
            #"展示|显示|给我|看看|画|作图|做成图|绘制|可视化|图表|改成|换成|改为|标出|对比|\b(?:show|draw|display|compare|graph|plot|charts?|visuali[sz](?:e|ation)|map (?:these|this|my|our|the|selected|csv)|switch to|change to)\b"#
        )
        private static let topics: [(Family, NSRegularExpression)] = [
            (.function, pattern(#"函数|曲线|正弦|余弦|[xy]\s*=|\b(?:function|sin|cos|tan|sine|cosine|curve)\b"#)),
            (.geography, pattern(#"地图|地点|经纬度|路线|轨迹|\b(?:map|locations?|coordinates|routes?)\b"#)),
            (.schedule, pattern(#"时间线|时间轴|项目排期|打卡记录|\b(?:timeline|schedule|habit tracker)\b"#)),
            (.distribution, pattern(#"分布|异常点|离群值|相关性|\b(?:distribution|outliers|correlation)\b"#)),
            (.composition, pattern(#"占比|构成|比例|\b(?:proportions?|composition|breakdown)\b"#)),
            (.trend, pattern(#"趋势|涨得最快|逐日|按月|走势|\b(?:trends?|over time|(?:daily|monthly) (?:totals|spending|expenses|sales|values|temperatures))\b"#)),
            (.comparison, pattern(#"支出|账本|花费|排名|\b(?:spending|expenses|ledger|ranking)\b"#))
        ]

        func rules(chinese: Bool) -> String {
            switch self {
            case .trend:
                return chinese
                    ? "趋势选 line，强调总量可用 area。每点按序给 label 或数值 x，数值 y 缺失时省略。示例 {\"kind\":\"line\",\"title\":\"示例\",\"sample\":true,\"points\":[{\"x\":1,\"y\":3},{\"x\":2,\"y\":5}]}"
                    : "Use line for trends or area for magnitude. Each ordered point has label or numeric x and numeric y. Omit y for gaps. Example {\"kind\":\"line\",\"title\":\"Example\",\"sample\":true,\"points\":[{\"x\":1,\"y\":3},{\"x\":2,\"y\":5}]}"
            case .comparison:
                return chinese
                    ? "类别比较用 bar，长名用 horizontalBar，分项总量用 stackedBar。每点给 label、数值 y。账本须有本轮获准来源。"
                    : "Compare categories with bar, long labels with horizontalBar, parts of totals with stackedBar. Use label and numeric y. Ledgers need a current authorized source."
            case .composition:
                return chinese
                    ? "非负且总和大于零的构成用 pie 或 donut，否则用 bar。每点给 label、数值 y。"
                    : "Use pie or donut only for nonnegative parts of a positive total. Otherwise use bar. Supply label and numeric y."
            case .distribution:
                return chinese
                    ? "分布选 histogram，离群值选 boxPlot。逐个提供原始 y，不预分箱。相关性用 scatter，给数值 x、y。"
                    : "Use histogram for distribution or boxPlot for outliers. Supply each raw y without binning. Use scatter with numeric x and y for correlation."
            case .schedule:
                return chinese
                    ? "事件用 timeline，区间用 gantt。标 label、start，区间加 end。每日强度用 calendarHeatmap，给 start、y。时间用带偏移的 ISO8601，timeZone 用 IANA。"
                    : "Use timeline for events, gantt for intervals. Supply label, start and interval end. Use calendarHeatmap with start and y for daily intensity. Use ISO8601 with offsets and IANA timeZone."
            case .geography:
                return chinese
                    ? "地点用 map，已知有序路径用 route。所选 CSV 必须有 label、latitude、longitude，可有 series。只提交 source 及 kind、title，由主机按原行序离线绘制。缺列先问，不定位、不推测路线、不外发坐标。"
                    : "Use map for places or route for an ordered known path. Selected CSV needs label, latitude, longitude and optional series. Submit only source with kind and title. Host draws offline in row order. Ask for missing columns. Never locate, infer routes or send coordinates elsewhere."
            case .function:
                return chinese
                    ? "函数用 function，参数曲线用 parametric。用 sampling 代替 points，例如 {\"y\":\"sin(x)\",\"lower\":-3.14,\"upper\":3.14,\"count\":201}。参数曲线给 x、y 两个关于 t 的算式。仅用受限数学运算，由主机采样并断开间断点。"
                    : "Choose function or parametric. Replace points with sampling, e.g. {\"y\":\"sin(x)\",\"lower\":-3.14,\"upper\":3.14,\"count\":201}. For parametric give x and y in t. Use bounded arithmetic only. Host samples and splits discontinuities."
            case .unspecified:
                return chinese
                    ? "趋势选 line，类别比较选 bar，非负且总和为正的构成选 pie。每点给 label、数值 y。"
                    : "Use line for trends, bar for categories, pie for nonnegative parts of a positive total. Use label and numeric y."
            }
        }
    }
}
