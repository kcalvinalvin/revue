package tunables

// Config holds client layout, typography, and gesture thresholds served live by revued
// so gesture tuning on the iPad requires no Swift rebuild.
type Config struct {
	Version              int     `json:"version"`
	RailSide             string  `json:"railSide"` // "left" (default) or "right"
	FontFamily           string  `json:"fontFamily"`
	FontSizePt           int     `json:"fontSizePt"`
	MinFontSizePt        int     `json:"minFontSizePt"`
	MaxFontSizePt        int     `json:"maxFontSizePt"`
	TabWidth             int     `json:"tabWidth"`
	ReadingLineMode      string  `json:"readingLineMode"`      // "thumb_band" (default) or "top"
	ThumbBandOffsetPt    float64 `json:"thumbBandOffsetPt"`    // ~85 mm -> 545 pt from bottom on 326 ppi @2x
	HitBoxMinCells       int     `json:"hitBoxMinCells"`       // 3 cells wide
	NameSnapRadiusPt     float64 `json:"nameSnapRadiusPt"`     // 24 pt
	LoupeDelayMs         int     `json:"loupeDelayMs"`         // 300 ms
	LoupeHysteresisPt    float64 `json:"loupeHysteresisPt"`    // 6 pt
	LoupeCancelRadiusPt  float64 `json:"loupeCancelRadiusPt"`  // 24 pt
	RestThresholdMs      int     `json:"restThresholdMs"`      // 1500 ms
	GutterMaxPressMs     int     `json:"gutterMaxPressMs"`     // 400 ms
	DecisionArmDelayMs   int     `json:"decisionArmDelayMs"`   // 400 ms
	ConfirmDelayMs       int     `json:"confirmDelayMs"`       // 600 ms
	ConfirmMinDistancePt float64 `json:"confirmMinDistancePt"` // 200 pt
	RailWidthPt          float64 `json:"railWidthPt"`          // 72 pt
	GutterWidthPt        float64 `json:"gutterWidthPt"`        // 44 pt
	StripHeightPt        float64 `json:"stripHeightPt"`        // 72 pt
	RailBottomEmptyPt    float64 `json:"railBottomEmptyPt"`    // 150 pt
	EdgeInsetPt          float64 `json:"edgeInsetPt"`          // 0 pt until A17 says otherwise
	Theme                string  `json:"theme"`                // "molokai" or "light"
}

// Default returns the locked SPEC.md defaults (left-hand rail, thumb band, Iosevka Fixed 15 pt).
func Default() Config {
	return Config{
		Version:              1,
		RailSide:             "left",
		FontFamily:           "Iosevka Fixed",
		FontSizePt:           15,
		MinFontSizePt:        12,
		MaxFontSizePt:        20,
		TabWidth:             4,
		ReadingLineMode:      "thumb_band",
		ThumbBandOffsetPt:    545,
		HitBoxMinCells:       3,
		NameSnapRadiusPt:     24,
		LoupeDelayMs:         300,
		LoupeHysteresisPt:    6,
		LoupeCancelRadiusPt:  24,
		RestThresholdMs:      1500,
		GutterMaxPressMs:     400,
		DecisionArmDelayMs:   400,
		ConfirmDelayMs:       600,
		ConfirmMinDistancePt: 200,
		RailWidthPt:          72,
		GutterWidthPt:        44,
		StripHeightPt:        72,
		RailBottomEmptyPt:    150,
		EdgeInsetPt:          0,
		Theme:                "molokai",
	}
}
