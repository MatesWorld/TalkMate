import i18next from "eslint-plugin-i18next";
import tsParser from "@typescript-eslint/parser";

// DESIGN.md's rules that a machine can check.
const designRules = [
  {
    selector:
      "JSXAttribute[name.name!='href'] :matches(Literal[value=/(^|[\\s\\[_,:]|(?<!url)\\()#[0-9a-fA-F]{3,8}\\b/], TemplateElement[value.raw=/(^|[\\s\\[_,:]|(?<!url)\\()#[0-9a-fA-F]{3,8}\\b/])",
    message:
      "Use a colour token from src/styles/theme.css, not a hard-coded colour.",
  },
  {
    selector:
      "JSXAttribute[name.name='className'] :matches(Literal[value=/\\brounded-(2xl|3xl|\\[)/], TemplateElement[value.raw=/\\brounded-(2xl|3xl|\\[)/])",
    message: "Use a corner token: rounded-xs, sm, md, lg, xl or full.",
  },
  {
    selector:
      "JSXAttribute[name.name='className'] :matches(Literal[value=/\\bbackdrop-blur/], TemplateElement[value.raw=/\\bbackdrop-blur/])",
    message: "No frosted glass or blur. Use a hairline and shadow-lifted.",
  },
];

// Popups get their behaviour from the UI SDK, through src/components/ui.
const popupRule = {
  selector:
    "JSXAttribute[name.name='role'] Literal[value=/^(dialog|alertdialog|tooltip|menu|listbox)$/]",
  message:
    "Use the popup from src/components/ui (the UI SDK), not a hand-made one.",
};

export default [
  {
    files: ["src/**/*.{ts,tsx}"],
    languageOptions: {
      parser: tsParser,
      parserOptions: {
        ecmaFeatures: {
          jsx: true,
        },
      },
    },
    plugins: {
      i18next,
    },
    rules: {
      // Catch text in JSX that should be translated
      "i18next/no-literal-string": [
        "error",
        {
          markupOnly: true, // Only check JSX content, not all strings
          ignoreAttribute: [
            "className",
            "style",
            "type",
            "id",
            "name",
            "key",
            "data-*",
            "aria-*",
          ], // Ignore common non-translatable attributes
        },
      ],
      "no-restricted-syntax": ["error", ...designRules, popupRule],
    },
  },
  {
    // The Setup Assistant's drawings carry their own colours.
    files: ["src/components/onboarding/**"],
    rules: { "no-restricted-syntax": ["error", popupRule] },
  },
  {
    // The TalkMate Bar's window never takes keyboard focus, so its menus are
    // its own. `ui` is where our popups are made.
    files: ["src/overlay/**", "src/components/ui/**"],
    rules: { "no-restricted-syntax": ["error", ...designRules] },
  },
];
