# pr-export

A simple shell script I vibe-coded that exports a GitHub Pull Request into a single Markdown file that’s easy to drop into an LLM for review (OR refactor).

What it includes:

- Full PR diff
- All unresolved review comments, each with the original diff hunk (no file contents fetched)

## Requirements

- `gh` (GitHub CLI), authenticated: `gh auth login`
- `jq`
- `awk`
- `base64`

## Usage

```
./pr_export.sh <PR number | PR URL> [-R owner/repo]
```

Examples:

```
./pr_export.sh 123
./pr_export.sh https://github.com/owner/repo/pull/123
./pr_export.sh 123 -R owner/repo
```

Output: `pr-<number>.md` in the current directory.

Notes:

- Uses GitHub GraphQL to fetch review threads and filters to unresolved only.
- Always prints each comment’s `diff_hunk` for consistent, compact context.

## Install (optional)

Add the folder to your PATH or symlink the script:

```
chmod +x "./pr_export.sh"
ln -sf "$(pwd)/pr_export.sh" /usr/local/bin/pr_export
```

Then run:

```
pr_export 123
```
