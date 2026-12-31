"""Generate the centered ring splash using the project's Dart image library."""

if __package__:
    from .generate_splash import generate
else:
    from generate_splash import generate


if __name__ == "__main__":
    generate("ring")
