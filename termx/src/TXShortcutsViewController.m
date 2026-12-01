// TXShortcutsViewController - see the header.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXShortcutsViewController.h"

#import "TXTerminalShortcut.h"
#import "TXTheme.h"

// The add/edit form, pushed on the same navigation stack. Three
// fields: name, an optional directory (empty means $HOME), and
// the command. Save stays disabled until the name and the command
// are both non-empty: a shortcut with nothing to run is not a
// shortcut.
@interface TXShortcutEditViewController : UIViewController <UITextFieldDelegate, UITextViewDelegate>
- (instancetype)initWithShortcut:(TXTerminalShortcut *)shortcut
                          onSave:(void (^)(TXTerminalShortcut *shortcut))onSave;
@end

@implementation TXShortcutEditViewController {
    TXTerminalShortcut *_shortcut;
    void (^_onSave)(TXTerminalShortcut *);
    UITextField *_nameField;
    UITextField *_directoryField;
    UITextView *_commandView;
    UIBarButtonItem *_saveItem;
}

- (instancetype)initWithShortcut:(TXTerminalShortcut *)shortcut
                          onSave:(void (^)(TXTerminalShortcut *))onSave {
    self = [super init];
    if (self) {
        _shortcut = shortcut;
        _onSave = [onSave copy];
        self.title = shortcut ? @"Edit Shortcut" : @"New Shortcut";
    }
    return self;
}

- (UILabel *)tx_fieldLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = TXThemeSecondaryTextColor();
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (UITextField *)tx_textFieldWithPlaceholder:(NSString *)placeholder text:(NSString *)text {
    UITextField *field = [[UITextField alloc] init];
    field.placeholder = placeholder;
    field.text = text;
    field.textColor = [UIColor whiteColor];
    field.font = [UIFont systemFontOfSize:17];
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.delegate = self;
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [field addTarget:self action:@selector(tx_fieldChanged)
    forControlEvents:UIControlEventEditingChanged];
    return field;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = TXThemeBackgroundColor();
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(tx_onCancel)];
    _saveItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemSave
                             target:self action:@selector(tx_onSave)];
    self.navigationItem.rightBarButtonItem = _saveItem;

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    _nameField = [self tx_textFieldWithPlaceholder:@"Name" text:_shortcut.name];
    _nameField.returnKeyType = UIReturnKeyNext;
    _directoryField = [self tx_textFieldWithPlaceholder:@"Directory (optional, default $HOME)"
                                                   text:_shortcut.directory];
    _directoryField.returnKeyType = UIReturnKeyNext;
    _commandView = [[UITextView alloc] init];
    _commandView.text = _shortcut.command;
    _commandView.textColor = [UIColor whiteColor];
    _commandView.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightRegular];
    _commandView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    _commandView.layer.cornerRadius = 8;
    _commandView.autocorrectionType = UITextAutocorrectionTypeNo;
    _commandView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _commandView.delegate = self;
    _commandView.translatesAutoresizingMaskIntoConstraints = NO;
    // Tapping empty space dismisses the keyboard: the command
    // view is the only tall field, and its own taps must still
    // reach it, so the recognizer does not cancel touches.
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(tx_dismissKeyboard)];
    dismissTap.cancelsTouchesInView = NO;
    [scroll addGestureRecognizer:dismissTap];

    [stack addArrangedSubview:[self tx_fieldLabel:@"NAME"]];
    [stack addArrangedSubview:_nameField];
    [stack addArrangedSubview:[self tx_fieldLabel:@"DIRECTORY"]];
    [stack addArrangedSubview:_directoryField];
    [stack addArrangedSubview:[self tx_fieldLabel:@"COMMAND"]];
    [stack addArrangedSubview:_commandView];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor constant:-16],
        [stack.widthAnchor constraintEqualToAnchor:scroll.widthAnchor constant:-32],
        [_nameField.heightAnchor constraintEqualToConstant:44],
        [_directoryField.heightAnchor constraintEqualToConstant:44],
        [_commandView.heightAnchor constraintEqualToConstant:160],
    ]];
    [self tx_updateSaveEnabled];
    [_nameField becomeFirstResponder];
}

- (void)tx_dismissKeyboard {
    [self.view endEditing:YES];
}

- (void)tx_fieldChanged {
    [self tx_updateSaveEnabled];
}

- (void)textViewDidChange:(UITextView *)textView {
    (void)textView;
    [self tx_updateSaveEnabled];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == _nameField) {
        [_directoryField becomeFirstResponder];
    } else if (textField == _directoryField) {
        [_commandView becomeFirstResponder];
    }
    return NO;
}

- (void)tx_updateSaveEnabled {
    NSString *name = [_nameField.text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *command = [_commandView.text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    _saveItem.enabled = (name.length > 0 && command.length > 0);
}

- (void)tx_onCancel {
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)tx_onSave {
    NSString *name = [_nameField.text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *directory = [_directoryField.text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    NSString *command = [_commandView.text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    TXTerminalShortcut *saved;
    if (_shortcut) {
        // Keep the identifier: the row is the same shortcut, edited.
        _shortcut.name = name;
        _shortcut.directory = directory;
        _shortcut.command = command;
        saved = _shortcut;
    } else {
        saved = [[TXTerminalShortcut alloc] initWithName:name
                                                directory:directory command:command];
    }
    if (_onSave) _onSave(saved);
    [self.navigationController popViewControllerAnimated:YES];
}

@end

@implementation TXShortcutsViewController {
    NSMutableArray<TXTerminalShortcut *> *_shortcuts;
}

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"Shortcuts";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = TXThemeBackgroundColor();
    _shortcuts = [[TXTerminalShortcut loadShortcuts] mutableCopy];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self action:@selector(tx_onAdd)];
    // Presented modally from the + menu it needs its own way
    // back; pushed from Settings the back button does it.
    if (self.navigationController.presentingViewController &&
        self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                 target:self action:@selector(tx_onDone)];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Shortcuts can change in the editor pushed above this list,
    // so reload from storage on every appearance.
    _shortcuts = [[TXTerminalShortcut loadShortcuts] mutableCopy];
    [self.tableView reloadData];
}

- (void)tx_onDone {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)tx_onAdd {
    [self tx_editShortcut:nil];
}

- (void)tx_editShortcut:(TXTerminalShortcut *)shortcut {
    __weak typeof(self) weakSelf = self;
    TXShortcutEditViewController *editor = [[TXShortcutEditViewController alloc]
        initWithShortcut:shortcut onSave:^(TXTerminalShortcut *saved) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf tx_saveShortcut:saved];
        }];
    [self.navigationController pushViewController:editor animated:YES];
}

// Insert a new shortcut, or replace the edited one in place
// (same identifier), then persist. The list reloads from storage
// in viewWillAppear when the editor pops.
- (void)tx_saveShortcut:(TXTerminalShortcut *)saved {
    NSUInteger existing = [_shortcuts indexOfObjectPassingTest:^BOOL(TXTerminalShortcut *s,
                                                                     NSUInteger idx, BOOL *stop) {
        (void)idx; (void)stop;
        return [s.identifier isEqualToString:saved.identifier];
    }];
    if (existing == NSNotFound) {
        [_shortcuts addObject:saved];
    } else {
        _shortcuts[existing] = saved;
    }
    [TXTerminalShortcut saveShortcuts:_shortcuts];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)_shortcuts.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const kCellID = @"TXShortcutCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                        reuseIdentifier:kCellID];
        cell.textLabel.textColor = [UIColor whiteColor];
        cell.textLabel.font = [UIFont systemFontOfSize:17];
        cell.detailTextLabel.textColor = TXThemeSecondaryTextColor();
        cell.detailTextLabel.font = [UIFont systemFontOfSize:14];
        cell.detailTextLabel.numberOfLines = 1;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    TXTerminalShortcut *shortcut = _shortcuts[(NSUInteger)indexPath.row];
    cell.textLabel.text = shortcut.name;
    // The command is the row's substance; the directory, when
    // set, prefixes it the way the shell will see it.
    cell.detailTextLabel.text = shortcut.directory.length
        ? [NSString stringWithFormat:@"%@ — %@", shortcut.directory, shortcut.command]
        : shortcut.command;
    cell.imageView.image = [UIImage systemImageNamed:[shortcut symbolName]];
    cell.imageView.tintColor = TXThemeSecondaryTextColor();
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self tx_editShortcut:_shortcuts[(NSUInteger)indexPath.row]];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    return YES;
}

- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete) return;
    [_shortcuts removeObjectAtIndex:(NSUInteger)indexPath.row];
    [TXTerminalShortcut saveShortcuts:_shortcuts];
    [tableView deleteRowsAtIndexPaths:@[indexPath]
                     withRowAnimation:UITableViewRowAnimationAutomatic];
}

@end
