use std::env;
use std::fs;
use std::io::Write;
use std::path::Path;
use std::process::{Command, ExitCode, Output, Stdio};

type Result<T> = std::result::Result<T, String>;

enum Failure {
    Invalid(String),
    Rejected(String),
    Ambiguous(String),
    NotSubmitted(String),
}

impl Failure {
    fn code(&self) -> u8 {
        match self {
            Self::Invalid(_) => 1,
            Self::Rejected(_) => 4,
            Self::Ambiguous(_) => 5,
            Self::NotSubmitted(_) => 6,
        }
    }

    fn message(&self) -> &str {
        match self {
            Self::Invalid(message)
            | Self::Rejected(message)
            | Self::Ambiguous(message)
            | Self::NotSubmitted(message) => message,
        }
    }
}

fn tool(executable: &str) -> Command {
    let mut command = Command::new(executable);
    command.env_clear().env("PATH", "/usr/bin:/bin");
    command
}

// A program that never started cannot have sent a request.
enum Execution {
    Unstarted(String),
    Failed(String),
}

impl From<Execution> for String {
    fn from(error: Execution) -> Self {
        match error {
            Execution::Unstarted(message) | Execution::Failed(message) => message,
        }
    }
}

fn execute(command: &mut Command, input: &[u8]) -> std::result::Result<Output, Execution> {
    let executable = command.get_program().to_string_lossy().into_owned();
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| Execution::Unstarted(format!("Cannot start {executable}: {e}")))?;
    let mut stdin = child.stdin.take().unwrap();
    let (output, write) = std::thread::scope(|scope| {
        let writer = scope.spawn(move || stdin.write_all(input));
        let output = child.wait_with_output().map_err(|e| e.to_string())?;
        let write = writer
            .join()
            .map_err(|_| format!("Cannot write to {executable}: writer panicked"))?;
        Ok::<_, String>((output, write))
    })
    .map_err(Execution::Failed)?;
    if !output.status.success() {
        return Err(Execution::Failed(format!("{executable} failed ({})", output.status)));
    }
    write.map_err(|e| Execution::Failed(format!("Cannot write to {executable}: {e}")))?;
    Ok(output)
}

fn sha256(bytes: &[u8]) -> Result<String> {
    let output = execute(
        tool("/usr/bin/openssl").args(["dgst", "-sha256", "-binary"]),
        bytes,
    )?;
    if output.stdout.len() != 32 {
        return Err("Unexpected SHA-256 output".into());
    }
    Ok(output
        .stdout
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect())
}

struct Archive {
    filename: String,
    version: String,
    digest: String,
    bytes: Vec<u8>,
}

impl Archive {
    fn read(path: &str, expected: &str) -> Result<Self> {
        let path = Path::new(path);
        let filename = path
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("");
        let version = filename
            .strip_prefix("Test-Mutation-")
            .and_then(|s| s.strip_suffix(".tar.gz"))
            .unwrap_or("");
        let components: Vec<_> = version.split('.').collect();
        if !(2..=3).contains(&components.len())
            || components
                .iter()
                .any(|n| n.is_empty() || !n.bytes().all(|b| b.is_ascii_digit()))
        {
            return Err("Expected a stable Test-Mutation distribution archive".into());
        }
        let bytes = fs::read(path).map_err(|e| format!("Cannot read candidate: {e}"))?;
        if bytes.is_empty() {
            return Err("The candidate archive is empty".into());
        }
        let digest = sha256(&bytes)?;
        if digest != expected {
            return Err("Local archive SHA-256 differs from the approved digest".into());
        }
        Ok(Self {
            filename: filename.to_owned(),
            version: version.to_owned(),
            digest,
            bytes,
        })
    }
}

struct Response {
    status: u16,
    body: Vec<u8>,
}

impl Response {
    fn has_json(&self, condition: &str) -> bool {
        let filter = format!("length == 1 and (.[0] | {condition})");
        execute(
            tool("/usr/bin/jq").args(["--slurp", "--exit-status", &filter]),
            &self.body,
        )
        .is_ok()
    }
}

fn curl(protocol: &str, url: &str) -> Command {
    let mut curl = tool("/usr/bin/curl");
    curl.args([
        "--disable",
        "--proto",
        protocol,
        "--silent",
        "--show-error",
        "--connect-timeout",
        "10",
        "--max-time",
        "60",
        "--write-out",
        "\n%{http_code}",
        "--url",
        url,
    ]);
    curl
}

fn exchange(curl: &mut Command, input: &[u8]) -> std::result::Result<Response, Execution> {
    let mut body = execute(curl, input)?.stdout;
    let end = body
        .iter()
        .rposition(|byte| *byte == b'\n')
        .ok_or_else(|| Execution::Failed("Missing HTTP status".into()))?;
    let status = std::str::from_utf8(&body[end + 1..])
        .ok()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| Execution::Failed("Invalid HTTP status".into()))?;
    body.truncate(end);
    Ok(Response { status, body })
}

fn request(protocol: &str, url: &str) -> Result<Response> {
    Ok(exchange(&mut curl(protocol, url), &[])?)
}

enum Outcome {
    Complete(String),
    MissingArchive,
    MissingIndex,
}

fn reconcile_archive(cpan: &str, protocol: &str, archive: &Archive) -> Result<Outcome> {
    let url = format!("{cpan}/authors/id/Y/YA/YASUNOBU/{}", archive.filename);
    let response = request(protocol, &url)?;
    match response.status {
        404 => Ok(Outcome::MissingArchive),
        200 if response.body.len() == archive.bytes.len()
            && sha256(&response.body)? == archive.digest =>
        {
            Ok(Outcome::Complete(format!(
                "Verified {} {url}",
                archive.digest
            )))
        }
        200 => Err(format!(
            "Published archive at {url} differs from the candidate"
        )),
        status => Err(format!("Archive lookup returned HTTP {status}")),
    }
}

fn package_index_matches(bytes: &[u8], archive: &Archive) -> Result<bool> {
    let unpacked = execute(
        tool("/usr/bin/gzip").args(["--decompress", "--stdout"]),
        bytes,
    )?;
    let text = std::str::from_utf8(&unpacked.stdout)
        .map_err(|_| "The main package index is not UTF-8".to_owned())?;
    let mut lines = text.lines();
    let mut header = Vec::new();
    let mut separated = false;
    for line in lines.by_ref() {
        if line.trim().is_empty() {
            separated = true;
            break;
        }
        header.push(line);
    }
    let field_is = |name: &str, value: &str| {
        header.iter().any(|line| {
            line.split_once(':')
                .is_some_and(|(key, actual)| key == name && actual.trim() == value)
        })
    };
    if !separated
        || !field_is("File", "02packages.details.txt")
        || !field_is("Columns", "package name, version, path")
    {
        return Err("The main package index has an invalid header".into());
    }
    let mut main_package = None;
    for line in lines.filter(|line| !line.trim().is_empty()) {
        let fields: Vec<_> = line.split_whitespace().collect();
        if fields.len() != 3 {
            return Err("The main package index has an invalid package row".into());
        }
        if fields[0] == "Test::Mutation" {
            if main_package.replace((fields[1], fields[2])).is_some() {
                return Err("The main package index contains duplicate package rows".into());
            }
        }
    }
    let expected_path = format!("Y/YA/YASUNOBU/{}", archive.filename);
    Ok(matches!(
        main_package,
        Some((version, path)) if version == archive.version && path == expected_path
    ))
}

fn reconcile_main_package_index(cpan: &str, protocol: &str, archive: &Archive) -> Result<Outcome> {
    let url = format!("{cpan}/modules/02packages.details.txt.gz");
    let response = request(protocol, &url)?;
    match response.status {
        404 => Ok(Outcome::MissingIndex),
        200 if package_index_matches(&response.body, archive)? => Ok(Outcome::Complete(format!(
            "Verified Test::Mutation {} in 02packages.details.txt",
            archive.version
        ))),
        200 => Ok(Outcome::MissingIndex),
        status => Err(format!("Main package index lookup returned HTTP {status}")),
    }
}

fn reconcile(cpan: &str, protocol: &str, archive: &Archive) -> Result<Outcome> {
    match reconcile_archive(cpan, protocol, archive)? {
        Outcome::Complete(archive_message) => {
            match reconcile_main_package_index(cpan, protocol, archive)? {
                Outcome::Complete(package_message) => Ok(Outcome::Complete(format!(
                    "{archive_message}. {package_message}"
                ))),
                outcome => Ok(outcome),
            }
        }
        outcome => Ok(outcome),
    }
}

fn token() -> Result<String> {
    let input = env::var("PAUSE_TOKEN").unwrap_or_default();
    let fields: Vec<_> = input.split(':').collect();
    let hex = |value: &str, length| {
        value.len() == length
            && value
                .bytes()
                .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
    };
    if matches!(fields.as_slice(), ["YASUNOBU", id, secret] if hex(id, 32) && hex(secret, 64)) {
        Ok(input)
    } else {
        Err("PAUSE_TOKEN must contain the complete upload token issued to YASUNOBU".into())
    }
}

fn permissions(metacpan: &str, protocol: &str) -> Result<String> {
    let author = request(protocol, &format!("{metacpan}/author/YASUNOBU"))?;
    if author.status != 200 || !author.has_json(r#".pauseid == "YASUNOBU""#) {
        return Err("Cannot confirm PAUSE account YASUNOBU in MetaCPAN".into());
    }
    let permission = request(protocol, &format!("{metacpan}/permission/Test::Mutation"))?;
    match permission.status {
        404 if permission.has_json(r#".code == 404 and .message == "Not found""#) => {
            Ok("Test::Mutation is unclaimed in the public permission index".into())
        }
        200 if permission.has_json(r#".module_name == "Test::Mutation" and
            (.owner == "YASUNOBU" or (.co_maintainers | type == "array" and any(.[]; . == "YASUNOBU")))"#) => {
            Ok("YASUNOBU holds indexing permission for Test::Mutation".into())
        }
        status => Err(format!("Cannot confirm indexing permission for Test::Mutation (HTTP {status})")),
    }
}

fn submit(
    pause: &str,
    metacpan: &str,
    protocol: &str,
    archive: &Archive,
) -> std::result::Result<Outcome, Failure> {
    let token = token().map_err(Failure::NotSubmitted)?;
    permissions(metacpan, protocol).map_err(Failure::NotSubmitted)?;
    let mut upload = curl(protocol, pause);
    upload.env("PAUSE_TOKEN", token).args([
        "--variable",
        "%PAUSE_TOKEN",
        "--expand-header",
        "Authorization: Bearer {{PAUSE_TOKEN}}",
        "--form",
        &format!(
            "file=@-;filename={};type=application/gzip",
            archive.filename
        ),
    ]);
    submission_reply(exchange(&mut upload, &archive.bytes), &archive.filename)
}

fn submission_reply(
    reply: std::result::Result<Response, Execution>,
    filename: &str,
) -> std::result::Result<Outcome, Failure> {
    match reply {
        Ok(response) if response.status == 200 && response.has_json(r#". == {"result":"Upload succeeded"}"#) => {
            Ok(Outcome::Complete(format!("PAUSE accepted {filename}. Verify the public archive with reconcile.")))
        }
        Ok(response) if (response.status == 400 && response.has_json(r#".error == ["Invalid token"] or .error == ["Invalid scope"] or .error == ["Out of allowed IP ranges"] or .error == "Empty file""#))
            || (response.status == 406 && response.has_json(r#".error == "Not accepted""#)) => {
            Err(Failure::Rejected(format!("PAUSE rejected {filename} (HTTP {})", response.status)))
        }
        Ok(response) => Err(Failure::Ambiguous(format!("PAUSE submission is unconfirmed (HTTP {}). Run reconcile for the same archive.", response.status))),
        Err(Execution::Unstarted(error)) => Err(Failure::NotSubmitted(format!("PAUSE received no request ({error})."))),
        Err(Execution::Failed(error)) => Err(Failure::Ambiguous(format!("PAUSE submission is unconfirmed ({error}). Run reconcile for the same archive."))),
    }
}

pub(crate) fn run(pause: &str, cpan: &str, metacpan: &str, protocol: &str) -> ExitCode {
    let args: Vec<_> = env::args().skip(1).collect();
    let outcome: std::result::Result<Outcome, Failure> = match args.as_slice() {
        [command] if command == "preflight" => token().and_then(|_| permissions(metacpan, protocol)).map(|permission| {
            Outcome::Complete(format!("{permission}. Token format verified locally; PAUSE authentication remains unverified."))
        }).map_err(Failure::Invalid),
        [command, path, digest] if command == "reconcile" || command == "publish" => {
            match Archive::read(path, digest) {
                Err(error) if command == "publish" => Err(Failure::NotSubmitted(error)),
                Err(error) => Err(Failure::Invalid(error)),
                Ok(archive) => match (command.as_str(), reconcile(cpan, protocol, &archive)) {
                    ("reconcile", Ok(outcome)) => Ok(outcome),
                    ("reconcile", Err(error)) => Err(Failure::Invalid(error)),
                    ("publish", Ok(Outcome::MissingArchive)) => {
                        submit(pause, metacpan, protocol, &archive)
                    }
                    ("publish", Ok(outcome)) => Ok(outcome),
                    ("publish", Err(error)) => Err(Failure::NotSubmitted(error)),
                    _ => unreachable!(),
                }
            }
        }
        _ => Err(Failure::Invalid("Usage: pause preflight | pause reconcile ARCHIVE SHA256 | pause publish ARCHIVE SHA256".into())),
    };
    match outcome {
        Ok(Outcome::Complete(message)) => {
            println!("{message}");
            ExitCode::SUCCESS
        }
        Ok(Outcome::MissingArchive) => {
            eprintln!("The author archive is not visible on CPAN");
            ExitCode::from(3)
        }
        Ok(Outcome::MissingIndex) => {
            eprintln!("The main package is not indexed on CPAN");
            ExitCode::from(3)
        }
        Err(error) => {
            eprintln!("{}", error.message());
            ExitCode::from(error.code())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_program_that_cannot_start_is_unstarted() {
        let result = execute(&mut tool("/nonexistent/curl"), b"");
        assert!(matches!(result, Err(Execution::Unstarted(_))));
    }

    #[test]
    fn only_an_unstarted_upload_proves_no_submission() {
        let unstarted = submission_reply(Err(Execution::Unstarted("Cannot start curl".into())), "a.tar.gz");
        assert!(matches!(unstarted, Err(Failure::NotSubmitted(_))));
        let failed = submission_reply(Err(Execution::Failed("curl failed".into())), "a.tar.gz");
        assert!(matches!(failed, Err(Failure::Ambiguous(_))));
    }
}

fn main() -> ExitCode {
    run(
        "https://pause.perl.org/api/upload",
        "https://cpan.metacpan.org",
        "https://fastapi.metacpan.org/v1",
        "=https",
    )
}
