use std::env;
use std::ffi::OsStr;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};

type Result<T> = std::result::Result<T, String>;
const REPO: &str = "P4suta/Test-Mutation";
const BOT: &str = "github-actions[bot]";
const ASSET_FIELDS: &str = "[.id,.name,.digest,.label,.uploader.login,.state,.size]|@tsv";
const EMPTY_DIGEST: &str =
    "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

fn required(name: &str) -> Result<String> {
    env::var(name).map_err(|_| format!("missing {name}"))
}

fn digest(value: &str, length: usize) -> bool {
    value.len() == length
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
}

fn perl_version(tag: &str) -> Option<String> {
    let components: Vec<_> = tag.strip_prefix('v')?.split('.').collect();
    let [major, minor, patch] = components.as_slice() else {
        return None;
    };
    let number = |s: &str| {
        let parsed = s.parse::<i32>().ok().filter(|n| *n >= 0)?;
        (s == parsed.to_string()).then_some(parsed)
    };
    let (major, minor, patch) = (number(major)?, number(minor)?, number(patch)?);
    if minor > 999 || patch > 999 {
        return None;
    }
    let mut decimal = format!("{major}.{minor:03}");
    if patch != 0 {
        decimal.push_str(&format!("{patch:03}"));
    }
    Some(decimal)
}

fn output(program: &str, args: &[&str]) -> Result<String> {
    let result = Command::new(program)
        .args(args)
        .output()
        .map_err(|e| format!("{program}: {e}"))?;
    if !result.status.success() {
        return Err(format!(
            "{program} {} failed ({})",
            args.first().unwrap_or(&""),
            result.status
        ));
    }
    String::from_utf8(result.stdout).map_err(|_| format!("{program} returned invalid text"))
}

fn sha256(path: &Path) -> Result<String> {
    let name = path.to_str().ok_or("invalid archive path")?;
    let result = output("shasum", &["-a", "256", "--", name])?;
    let value = result.split_whitespace().next().unwrap_or("");
    if digest(value, 64) {
        Ok(value.to_owned())
    } else {
        Err("invalid SHA-256 output".into())
    }
}

struct Candidate {
    sha: String,
    tag: String,
    id: String,
    archive: String,
    checksum: String,
    candidate_dir: PathBuf,
    staging_dir: PathBuf,
}

#[derive(Clone, PartialEq)]
struct Asset {
    id: u64,
    digest: String,
    fields: String,
    outcome: Option<SubmissionOutcome>,
}

#[derive(Clone, Copy, PartialEq)]
enum AssetKind {
    Archive,
    Receipt,
    Submission,
}

#[derive(Clone, Copy, PartialEq)]
enum SubmissionOutcome {
    Attempted,
    Rejected,
    NotSubmitted,
}

impl SubmissionOutcome {
    fn parse(value: &str) -> Result<Self> {
        match value {
            "rejected" => Ok(Self::Rejected),
            "not-submitted" => Ok(Self::NotSubmitted),
            _ => Err("retry outcome must be rejected or not-submitted".into()),
        }
    }

    fn state(self) -> PublicationState {
        match self {
            Self::Attempted => PublicationState::Attempted,
            Self::Rejected => PublicationState::Rejected,
            Self::NotSubmitted => PublicationState::NotSubmitted,
        }
    }
}

#[derive(PartialEq)]
struct Starter {
    id: u64,
    kind: AssetKind,
    fields: String,
}

struct Release {
    draft: bool,
    archive: Option<Asset>,
    receipt: Option<Asset>,
    submission: Option<Asset>,
    starter: Option<Starter>,
}

#[derive(Clone, Copy, PartialEq)]
enum PublicationState {
    Empty,
    Staged,
    Claimed,
    Attempted,
    Rejected,
    NotSubmitted,
    PublishedClaimed,
    PublishedAttempted,
}

impl Release {
    fn state(&self) -> Result<PublicationState> {
        match (
            self.draft,
            self.archive.is_some(),
            self.receipt.is_some(),
            self.submission.as_ref().and_then(|asset| asset.outcome),
        ) {
            (true, false, false, None) => Ok(PublicationState::Empty),
            (true, true, false, None) => Ok(PublicationState::Staged),
            (true, true, true, None) => Ok(PublicationState::Claimed),
            (true, true, true, Some(SubmissionOutcome::Attempted)) => {
                Ok(PublicationState::Attempted)
            }
            (true, true, true, Some(SubmissionOutcome::Rejected)) => Ok(PublicationState::Rejected),
            (true, true, true, Some(SubmissionOutcome::NotSubmitted)) => {
                Ok(PublicationState::NotSubmitted)
            }
            (false, true, true, None) => Ok(PublicationState::PublishedClaimed),
            (false, true, true, Some(SubmissionOutcome::Attempted)) => {
                Ok(PublicationState::PublishedAttempted)
            }
            _ => Err("the release assets do not form a publication state".into()),
        }
    }
}

impl Candidate {
    fn from_env() -> Result<Self> {
        let sha = required("CPAN_SOURCE_SHA")?;
        let tag = required("CPAN_TAG")?;
        let id = required("CPAN_RELEASE_ID")?;
        let version = required("CPAN_VERSION")?;
        let checksum = required("CPAN_ARCHIVE_SHA256")?;
        if required("GITHUB_REPOSITORY")? != REPO || !digest(&sha, 40) || !digest(&checksum, 64) {
            return Err("invalid release repository, source or checksum".into());
        }
        if id
            .parse::<u64>()
            .ok()
            .filter(|n| *n != 0)
            .map(|n| n.to_string())
            .as_deref()
            != Some(&id)
            || perl_version(&tag).as_deref() != Some(&version)
        {
            return Err("release ID, tag and Perl version must identify a stable release".into());
        }
        Ok(Self {
            sha,
            tag,
            id,
            checksum,
            archive: format!("Test-Mutation-{version}.tar.gz"),
            candidate_dir: required("CPAN_CANDIDATE_DIR")?.into(),
            staging_dir: required("CPAN_STAGING_DIR")?.into(),
        })
    }

    fn receipt(&self) -> String {
        format!("{}.sha256", self.archive)
    }

    fn submission(&self) -> String {
        format!("{}.submission", self.archive)
    }

    fn inspect_release(&self) -> Result<Release> {
        let base = format!("repos/{REPO}/releases/{}", self.id);
        let response = output(
            "gh",
            &[
                "api",
                &base,
                "--jq",
                "[.tag_name,.target_commitish,.draft,.id]|@tsv",
            ],
        )?;
        let parts: Vec<_> = response.trim_end().split('\t').collect();
        let [tag, source, state, id] = parts.as_slice() else {
            return Err("invalid GitHub release".into());
        };
        if *tag != self.tag
            || *source != self.sha
            || *id != self.id
            || !matches!(*state, "true" | "false")
        {
            return Err("the draft does not match the selected release".into());
        }
        let tagged = output(
            "gh",
            &[
                "api",
                &format!("repos/{REPO}/git/ref/tags/{}", self.tag),
                "--jq",
                "[.object.type,.object.sha]|@tsv",
            ],
        )?;
        if tagged.trim_end().split_once('\t') != Some(("commit", self.sha.as_str())) {
            return Err("the release tag points to another commit".into());
        }
        let mut release = Release {
            draft: *state == "true",
            archive: None,
            receipt: None,
            submission: None,
            starter: None,
        };
        let assets = output(
            "gh",
            &[
                "api",
                &format!("{base}/assets"),
                "--paginate",
                "--jq",
                &format!(".[]|{ASSET_FIELDS}"),
            ],
        )?;
        let receipt = self.receipt();
        let submission = self.submission();
        for row in assets.lines() {
            let fields: Vec<_> = row.split('\t').collect();
            let [raw_id, name, hash, label, login, state, size] = fields.as_slice() else {
                return Err("invalid GitHub asset".into());
            };
            let id = raw_id
                .parse::<u64>()
                .ok()
                .filter(|value| *value > 0 && value.to_string() == *raw_id)
                .ok_or("invalid asset ID")?;
            let kind = if *name == self.archive {
                AssetKind::Archive
            } else if *name == receipt {
                AssetKind::Receipt
            } else if *name == submission {
                AssetKind::Submission
            } else {
                return Err(format!("unexpected release asset {name}"));
            };
            let destination = match kind {
                AssetKind::Archive => &mut release.archive,
                AssetKind::Receipt => &mut release.receipt,
                AssetKind::Submission => &mut release.submission,
            };
            if destination.is_some() {
                return Err(format!("duplicate release asset {name}"));
            }
            if *login != BOT {
                return Err(format!("unexpected uploader of {name}"));
            }
            if *state == "starter" {
                if !release.draft
                    || release.starter.is_some()
                    || *size != "0"
                    || !matches!(*hash, "" | EMPTY_DIGEST)
                    || (!label.is_empty() && *label != self.sha)
                {
                    return Err(format!("unexpected incomplete upload of {name}"));
                }
                release.starter = Some(Starter {
                    id,
                    kind,
                    fields: row.to_owned(),
                });
                continue;
            }
            let outcome = match kind {
                AssetKind::Submission if *label == self.sha => Some(SubmissionOutcome::Attempted),
                AssetKind::Submission if *label == format!("{}:rejected", self.sha) => {
                    Some(SubmissionOutcome::Rejected)
                }
                AssetKind::Submission if *label == format!("{}:not-submitted", self.sha) => {
                    Some(SubmissionOutcome::NotSubmitted)
                }
                AssetKind::Submission => return Err(format!("unexpected origin of {name}")),
                _ if *label != self.sha => return Err(format!("unexpected origin of {name}")),
                _ => None,
            };
            if *state != "uploaded" {
                return Err(format!("unexpected origin of {name}"));
            }
            let hash = hash
                .strip_prefix("sha256:")
                .filter(|v| digest(v, 64))
                .ok_or("asset has no verified SHA-256")?;
            *destination = Some(Asset {
                id,
                digest: hash.to_owned(),
                fields: row.to_owned(),
                outcome,
            });
        }
        if let Some(starter) = &release.starter {
            let predecessors = match starter.kind {
                AssetKind::Archive => {
                    release.archive.is_none()
                        && release.receipt.is_none()
                        && release.submission.is_none()
                }
                AssetKind::Receipt => {
                    release.archive.is_some()
                        && release.receipt.is_none()
                        && release.submission.is_none()
                }
                AssetKind::Submission => {
                    release.archive.is_some()
                        && release.receipt.is_some()
                        && release.submission.is_none()
                }
            };
            let duplicate_id = [
                release.archive.as_ref(),
                release.receipt.as_ref(),
                release.submission.as_ref(),
            ]
            .into_iter()
            .flatten()
            .any(|asset| asset.id == starter.id);
            if !release.draft || !predecessors || duplicate_id {
                return Err("the incomplete upload conflicts with other release assets".into());
            }
        }
        if release.receipt.is_none()
            && release
                .archive
                .as_ref()
                .is_some_and(|asset| asset.digest != self.checksum)
        {
            return Err("the unreserved archive differs from the verified candidate".into());
        }
        Ok(release)
    }

    fn read_release(&self) -> Result<Release> {
        let release = self.inspect_release()?;
        if release.starter.is_some() {
            return Err("restage the interrupted GitHub upload before continuing".into());
        }
        release.state()?;
        Ok(release)
    }

    fn prepare_release(&self) -> Result<Release> {
        let release = self.inspect_release()?;
        if let Some(starter) = release.starter {
            let current = self.inspect_release()?;
            match &current.starter {
                None => return Ok(current),
                Some(observed) if *observed == starter => {}
                Some(_) => return Err("the incomplete release asset changed".into()),
            }
            let path = format!("repos/{REPO}/releases/assets/{}", starter.id);
            let current_asset = output("gh", &["api", &path, "--jq", ASSET_FIELDS])?;
            if current_asset.trim_end() != starter.fields {
                return self.read_release();
            }
            output("gh", &["api", "--method", "DELETE", &path])?;
            return self.read_release();
        }
        Ok(release)
    }

    fn upload(&self, path: &Path) -> Result<()> {
        let asset = format!(
            "{}#{}",
            path.to_str().ok_or("invalid asset path")?,
            self.sha
        );
        output(
            "gh",
            &["release", "upload", &self.tag, &asset, "--repo", REPO],
        )
        .map(|_| ())
    }

    fn download(&self, asset: &Asset, path: &Path) -> Result<()> {
        let fd = File::create(path).map_err(|e| e.to_string())?;
        let status = Command::new("gh")
            .args([
                "api",
                &format!("repos/{REPO}/releases/assets/{}", asset.id),
                "-H",
                "Accept: application/octet-stream",
            ])
            .stdout(Stdio::from(fd))
            .status()
            .map_err(|e| e.to_string())?;
        if status.success() {
            Ok(())
        } else {
            Err("cannot download the original release asset".into())
        }
    }

    fn marker(&self, name: &str, hash: &str) -> Result<PathBuf> {
        let path = self.staging_dir.join(name);
        fs::write(&path, format!("{hash}  {}\n", self.archive)).map_err(|e| e.to_string())?;
        Ok(path)
    }

    fn check_marker(&self, asset: Option<&Asset>, name: &str, hash: &str) -> Result<()> {
        let path = self.marker(name, hash)?;
        if let Some(asset) = asset {
            if asset.digest != sha256(&path)? {
                return Err(format!("the uploaded {name} names different bytes"));
            }
        }
        Ok(())
    }

    fn check_receipt(&self, release: &Release, hash: &str) -> Result<()> {
        self.check_marker(release.receipt.as_ref(), &self.receipt(), hash)?;
        if release.receipt.is_none() && !release.draft {
            return Err("the public release lacks its checksum".into());
        }
        Ok(())
    }

    fn check_submission(&self, release: &Release, hash: &str) -> Result<()> {
        self.check_marker(release.submission.as_ref(), &self.submission(), hash)
    }

    fn stage(&self) -> Result<()> {
        let candidate = self.candidate_dir.join(&self.archive);
        if sha256(&candidate)? != self.checksum {
            return Err("candidate archive checksum mismatch".into());
        }
        let mut release = self.prepare_release()?;
        if release.state()? == PublicationState::Empty {
            self.upload(&candidate)?;
            release = self.read_release()?;
            if release.state()? != PublicationState::Staged
                || release.archive.as_ref().map(|a| &a.digest) != Some(&self.checksum)
            {
                return Err("GitHub did not retain the verified bytes".into());
            }
        }
        let state = release.state()?;
        let archive = release.archive.as_ref().ok_or("missing release archive")?;
        fs::create_dir_all(&self.staging_dir).map_err(|e| e.to_string())?;
        let staged = self.staging_dir.join(&self.archive);
        if archive.digest == self.checksum {
            fs::copy(candidate, &staged).map_err(|e| e.to_string())?;
        } else {
            self.download(archive, &staged)?;
        }
        if sha256(&staged)? != archive.digest {
            return Err("staged archive differs from its original bytes".into());
        }
        self.check_receipt(&release, &archive.digest)?;
        self.check_submission(&release, &archive.digest)?;
        println!("sha256={}", archive.digest);
        println!(
            "action={}",
            match state {
                PublicationState::Staged => "prepare",
                PublicationState::Claimed => "submit",
                PublicationState::Rejected | PublicationState::NotSubmitted => "recover",
                PublicationState::Attempted
                | PublicationState::PublishedClaimed
                | PublicationState::PublishedAttempted => "reconcile",
                PublicationState::Empty => return Err("release archive is missing".into()),
            }
        );
        Ok(())
    }

    fn claim(&self) -> Result<()> {
        let mut release = self.prepare_release()?;
        let archive = release
            .archive
            .as_ref()
            .ok_or("cannot submit without a verified draft archive")?;
        let staged = self.staging_dir.join(&self.archive);
        if sha256(&staged)? != archive.digest {
            return Err("staged bytes do not match the attached archive".into());
        }
        self.check_receipt(&release, &archive.digest)?;
        self.check_submission(&release, &archive.digest)?;
        match release.state()? {
            PublicationState::Staged => {
                let digest = archive.digest.clone();
                self.upload(&self.staging_dir.join(self.receipt()))?;
                release = self.read_release()?;
                if release.state()? != PublicationState::Claimed
                    || release.archive.as_ref().map(|asset| &asset.digest) != Some(&digest)
                {
                    return Err("upload reservation is missing".into());
                }
                self.check_receipt(&release, &digest)?;
                println!("action=submit");
            }
            PublicationState::Claimed => println!("action=submit"),
            PublicationState::Rejected | PublicationState::NotSubmitted => {
                println!("action=recover")
            }
            PublicationState::Attempted
            | PublicationState::PublishedClaimed
            | PublicationState::PublishedAttempted => println!("action=reconcile"),
            PublicationState::Empty => {
                return Err("cannot claim without a verified draft archive".into());
            }
        }
        Ok(())
    }

    fn begin(&self) -> Result<()> {
        let mut release = self.prepare_release()?;
        let archive = release
            .archive
            .as_ref()
            .ok_or("cannot begin without a verified draft archive")?;
        let digest = archive.digest.clone();
        let staged = self.staging_dir.join(&self.archive);
        if sha256(&staged)? != digest {
            return Err("staged bytes do not match the attached archive".into());
        }
        self.check_receipt(&release, &digest)?;
        self.check_submission(&release, &digest)?;
        match release.state()? {
            PublicationState::Claimed => {
                self.upload(&self.staging_dir.join(self.submission()))?;
                release = self.read_release()?;
                if release.state()? != PublicationState::Attempted
                    || release.archive.as_ref().map(|asset| &asset.digest) != Some(&digest)
                {
                    return Err("submission attempt is missing".into());
                }
                self.check_receipt(&release, &digest)?;
                self.check_submission(&release, &digest)?;
                println!("action=submit");
            }
            PublicationState::Attempted
            | PublicationState::PublishedClaimed
            | PublicationState::PublishedAttempted => println!("action=reconcile"),
            PublicationState::Empty
            | PublicationState::Staged
            | PublicationState::Rejected
            | PublicationState::NotSubmitted => {
                return Err("cannot begin without a durable claim".into());
            }
        }
        Ok(())
    }

    fn retry_rejected(&self, outcome: Option<SubmissionOutcome>) -> Result<()> {
        let mut release = self.read_release()?;
        let archive = release.archive.clone();
        let receipt = release.receipt.clone();
        if release.state()? == PublicationState::Claimed {
            return Ok(());
        }
        let desired = match release.state()? {
            PublicationState::Attempted => outcome
                .filter(|value| *value != SubmissionOutcome::Attempted)
                .ok_or("an attempted submission needs a provider outcome")?,
            PublicationState::Rejected => SubmissionOutcome::Rejected,
            PublicationState::NotSubmitted => SubmissionOutcome::NotSubmitted,
            _ => return Err("only a retryable draft attempt can be recovered".into()),
        };
        if outcome.is_some_and(|value| value != desired) {
            return Err("the recorded retry outcome differs from the provider result".into());
        }
        for _ in 0..3 {
            if release.state()? == desired.state() {
                break;
            }
            if release.state()? != PublicationState::Attempted {
                return Err("the submission outcome changed before it was recorded".into());
            }
            let attempted = release
                .submission
                .as_ref()
                .ok_or("submission attempt is missing")?;
            let path = format!("repos/{REPO}/releases/assets/{}", attempted.id);
            let label = match desired {
                SubmissionOutcome::Rejected => format!("label={}:rejected", self.sha),
                SubmissionOutcome::NotSubmitted => {
                    format!("label={}:not-submitted", self.sha)
                }
                SubmissionOutcome::Attempted => unreachable!(),
            };
            let _ = output(
                "gh",
                &[
                    "api",
                    "--method",
                    "PATCH",
                    &path,
                    "-f",
                    &label,
                    "--jq",
                    ASSET_FIELDS,
                ],
            );
            release = self.read_release()?;
            if release.archive != archive || release.receipt != receipt {
                return Err("the release changed while recording the retry outcome".into());
            }
        }
        if release.state()? != desired.state() {
            return Err("the provider outcome was not recorded for retry".into());
        }
        let attempted = release
            .submission
            .as_ref()
            .ok_or("submission outcome is missing")?
            .clone();
        let path = format!("repos/{REPO}/releases/assets/{}", attempted.id);
        let current_asset = output("gh", &["api", &path, "--jq", ASSET_FIELDS])?;
        if current_asset.trim_end() != attempted.fields {
            return Err("the submission outcome changed before cleanup".into());
        }
        let deletion = output("gh", &["api", "--method", "DELETE", &path]);
        let recovered = self.read_release()?;
        if recovered.state()? == PublicationState::Claimed
            && recovered.archive == archive
            && recovered.receipt == receipt
        {
            return Ok(());
        }
        if recovered.state()? == desired.state()
            && recovered.archive == archive
            && recovered.receipt == receipt
            && recovered.submission.as_ref() == Some(&attempted)
        {
            return Err(deletion
                .err()
                .unwrap_or_else(|| "the retry outcome remains attached after cleanup".into()));
        }
        Err("the release changed while cleaning the retry outcome".into())
    }

    fn finish(&self) -> Result<()> {
        let release = self.read_release()?;
        match release.state()? {
            PublicationState::Claimed
            | PublicationState::Attempted
            | PublicationState::PublishedClaimed
            | PublicationState::PublishedAttempted => {}
            PublicationState::Empty
            | PublicationState::Staged
            | PublicationState::Rejected
            | PublicationState::NotSubmitted => {
                return Err("cannot publish without a reserved submission".into());
            }
        }
        let archive = release.archive.as_ref().ok_or("missing release archive")?;
        let staged = self.staging_dir.join(&self.archive);
        if sha256(&staged)? != archive.digest {
            return Err("staged bytes do not match the attached archive".into());
        }
        self.check_receipt(&release, &archive.digest)?;
        self.check_submission(&release, &archive.digest)?;
        let status = Command::new("pause")
            .args([
                OsStr::new("reconcile"),
                staged.as_os_str(),
                OsStr::new(&archive.digest),
            ])
            .status()
            .map_err(|e| e.to_string())?;
        if !status.success() {
            return Err("the registry has not confirmed the original bytes".into());
        }
        if release.draft {
            output(
                "gh",
                &[
                    "release",
                    "edit",
                    &self.tag,
                    "--draft=false",
                    "--repo",
                    REPO,
                ],
            )?;
            if self.read_release()?.draft {
                return Err("GitHub did not publish the release".into());
            }
        }
        Ok(())
    }
}

fn run() -> Result<()> {
    let candidate = Candidate::from_env()?;
    let arguments: Vec<_> = env::args().skip(1).collect();
    match arguments.as_slice() {
        [command] if command == "stage" => candidate.stage(),
        [command] if command == "claim" => candidate.claim(),
        [command] if command == "begin" => candidate.begin(),
        [command] if command == "retry-rejected" => candidate.retry_rejected(None),
        [command, outcome] if command == "retry-rejected" => {
            candidate.retry_rejected(Some(SubmissionOutcome::parse(outcome)?))
        }
        [command] if command == "finish" => candidate.finish(),
        _ => Err("expected stage, claim, begin, retry-rejected or finish".into()),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("draft: {error}");
            ExitCode::FAILURE
        }
    }
}
